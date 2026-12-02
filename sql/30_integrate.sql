-- =====================================================================
-- 30_integrate.sql      staging  ->  mart (serving layer)
--
-- The three sources are combined on the five-digit county FIPS code.
--   * Zillow gives the market asking rent new tenants face (monthly, 2024)
--   * ACS gives local incomes, existing tenants' rent and rent burden
--   * BLS gives the 2024 unemployment rate
--
-- Outputs
--   mart.ref_state                   state FIPS / abbreviation / name reference
--   mart.dim_county                  every county seen in any source + coverage flags
--   mart.zillow_rent_monthly_2024    monthly ZORI for counties with a complete 2024
--   mart.county_affordability_2024   ONE ROW PER COUNTY in the study pool, all measures
--                                    + the combined affordability measure and ranks
-- Every check is written to ops.quality_log (source = 'integration').
-- =====================================================================

DROP TABLE IF EXISTS mart.county_affordability_2024, mart.zillow_rent_monthly_2024,
                     mart.dim_county, mart.ref_state CASCADE;

CREATE TABLE mart.ref_state (state_fips text PRIMARY KEY, state_abbr text NOT NULL, state_name text NOT NULL);
INSERT INTO mart.ref_state VALUES
 ('01','AL','Alabama'),('02','AK','Alaska'),('04','AZ','Arizona'),('05','AR','Arkansas'),
 ('06','CA','California'),('08','CO','Colorado'),('09','CT','Connecticut'),('10','DE','Delaware'),
 ('11','DC','District of Columbia'),('12','FL','Florida'),('13','GA','Georgia'),('15','HI','Hawaii'),
 ('16','ID','Idaho'),('17','IL','Illinois'),('18','IN','Indiana'),('19','IA','Iowa'),('20','KS','Kansas'),
 ('21','KY','Kentucky'),('22','LA','Louisiana'),('23','ME','Maine'),('24','MD','Maryland'),
 ('25','MA','Massachusetts'),('26','MI','Michigan'),('27','MN','Minnesota'),('28','MS','Mississippi'),
 ('29','MO','Missouri'),('30','MT','Montana'),('31','NE','Nebraska'),('32','NV','Nevada'),
 ('33','NH','New Hampshire'),('34','NJ','New Jersey'),('35','NM','New Mexico'),('36','NY','New York'),
 ('37','NC','North Carolina'),('38','ND','North Dakota'),('39','OH','Ohio'),('40','OK','Oklahoma'),
 ('41','OR','Oregon'),('42','PA','Pennsylvania'),('44','RI','Rhode Island'),('45','SC','South Carolina'),
 ('46','SD','South Dakota'),('47','TN','Tennessee'),('48','TX','Texas'),('49','UT','Utah'),
 ('50','VT','Vermont'),('51','VA','Virginia'),('53','WA','Washington'),('54','WV','West Virginia'),
 ('55','WI','Wisconsin'),('56','WY','Wyoming');

-- 1. County dimension: union of all keys (50 states + DC only) with coverage flags.
CREATE TABLE mart.dim_county AS
WITH keys AS (
    SELECT fips FROM staging.zillow_county
    UNION SELECT fips FROM staging.acs_county_2024
    UNION SELECT fips FROM staging.bls_county_2024
)
SELECT k.fips,
       left(k.fips, 2) AS state_fips,
       COALESCE(a.county_name,
                regexp_replace(b.area_name, ',\s*[A-Z]{2}$', ''),
                z.county_name)                                   AS county_name,
       s.state_abbr, s.state_name,
       (z.fips IS NOT NULL)                                      AS in_zillow,
       COALESCE(zy.complete_2024, false)                         AS zillow_complete_2024,
       (a.fips IS NOT NULL)                                      AS in_acs,
       (b.fips IS NOT NULL)                                      AS in_bls
  FROM keys k
  JOIN mart.ref_state s ON s.state_fips = left(k.fips, 2)        -- drops Puerto Rico
  LEFT JOIN staging.zillow_county      z  ON z.fips  = k.fips
  LEFT JOIN staging.zillow_county_2024 zy ON zy.fips = k.fips
  LEFT JOIN staging.acs_county_2024    a  ON a.fips  = k.fips
  LEFT JOIN staging.bls_county_2024    b  ON b.fips  = k.fips;
ALTER TABLE mart.dim_county ADD PRIMARY KEY (fips);

-- 2. Monthly 2024 rents for counties with all twelve months.
CREATE TABLE mart.zillow_rent_monthly_2024 AS
SELECT m.fips, m.month, round(m.zori_usd, 2) AS zori_usd
  FROM staging.zillow_rent_monthly m
  JOIN staging.zillow_county_2024 y ON y.fips = m.fips AND y.complete_2024
 WHERE extract(year FROM m.month) = 2024;
ALTER TABLE mart.zillow_rent_monthly_2024 ADD PRIMARY KEY (fips, month);

-- 3. Study pool: complete Zillow 2024 AND ACS renter income AND BLS rate.
CREATE TABLE mart.county_affordability_2024 AS
WITH pool AS (
    SELECT d.fips, d.county_name, d.state_abbr, d.state_name,
           round(z.zori_mean, 2)            AS zori_mean_2024,
           round(z.zori_jan, 2)             AS zori_jan_2024,
           round(z.zori_dec, 2)             AS zori_dec_2024,
           round(z.change_jan_dec_pct, 2)   AS zori_change_pct_2024,
           a.median_gross_rent              AS acs_median_gross_rent,
           a.median_hh_income, a.median_renter_income,
           a.rent_pct_income_median         AS acs_rent_pct_income_median,
           a.pct_rent_burdened, a.pct_burdened_under35,
           a.rent_reliable, a.renter_income_reliable,
           b.labor_force, b.unemployed, b.unemployment_rate_pct,
           -- Combined affordability measure (Zillow rent x ACS income):
           -- a year of typical market asking rent as a share of the median renter household income.
           round(100 * z.zori_mean * 12 / a.median_renter_income, 2) AS rent_to_renter_income_pct,
           round(100 * z.zori_mean * 12 / a.median_hh_income, 2)     AS rent_to_hh_income_pct,
           -- How much more a new mover pays than existing tenants (asking rent vs ACS gross rent).
           round(100 * (z.zori_mean / a.median_gross_rent - 1), 1)   AS market_premium_over_acs_rent_pct
      FROM mart.dim_county d
      JOIN staging.zillow_county_2024 z ON z.fips = d.fips AND z.complete_2024
      JOIN staging.acs_county_2024    a ON a.fips = d.fips AND a.median_renter_income > 0
      JOIN staging.bls_county_2024    b ON b.fips = d.fips
), ranked AS (
    SELECT p.*,
           rank() OVER (ORDER BY zori_mean_2024)            AS rent_rank,            -- 1 = cheapest market rent
           rank() OVER (ORDER BY rent_to_renter_income_pct) AS affordability_rank,   -- 1 = lowest rent burden
           rank() OVER (ORDER BY unemployment_rate_pct)     AS unemployment_rank,    -- 1 = lowest unemployment
           percent_rank() OVER (ORDER BY rent_to_renter_income_pct) AS pr_ratio,
           percent_rank() OVER (ORDER BY unemployment_rate_pct)     AS pr_unemp
      FROM pool p
), medians AS (
    SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY rent_to_renter_income_pct) AS med_ratio,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY unemployment_rate_pct)     AS med_unemp
      FROM pool
)
SELECT r.fips, r.county_name, r.state_abbr, r.state_name,
       r.zori_mean_2024, r.zori_jan_2024, r.zori_dec_2024, r.zori_change_pct_2024,
       r.acs_median_gross_rent, r.median_hh_income, r.median_renter_income,
       r.acs_rent_pct_income_median, r.pct_rent_burdened, r.pct_burdened_under35,
       r.labor_force, r.unemployed, r.unemployment_rate_pct,
       r.rent_to_renter_income_pct, r.rent_to_hh_income_pct, r.market_premium_over_acs_rent_pct,
       (r.rent_to_renter_income_pct <= 30)                           AS affordable_at_30pct,
       r.rent_rank, r.affordability_rank, r.unemployment_rank,
       -- Balance score 0-100: average of the two percentile positions (lower ratio and lower
       -- unemployment are better), so 100 = best on both, 0 = worst on both.
       round((100 * (1 - (r.pr_ratio + r.pr_unemp) / 2))::numeric, 1) AS balance_score,
       CASE WHEN r.rent_to_renter_income_pct <= m.med_ratio AND r.unemployment_rate_pct <= m.med_unemp
                THEN 'A: more affordable, lower unemployment'
            WHEN r.rent_to_renter_income_pct <= m.med_ratio
                THEN 'B: more affordable, higher unemployment'
            WHEN r.unemployment_rate_pct <= m.med_unemp
                THEN 'C: less affordable, lower unemployment'
            ELSE 'D: less affordable, higher unemployment' END       AS quadrant,
       r.rent_reliable, r.renter_income_reliable,
       (r.rent_reliable AND r.renter_income_reliable)                AS acs_estimates_reliable
  FROM ranked r CROSS JOIN medians m;
ALTER TABLE mart.county_affordability_2024
    ADD PRIMARY KEY (fips),
    ADD COLUMN balance_rank integer;
UPDATE mart.county_affordability_2024 t
   SET balance_rank = s.rk
  FROM (SELECT fips, rank() OVER (ORDER BY balance_score DESC, rent_to_renter_income_pct) AS rk
          FROM mart.county_affordability_2024) s
 WHERE s.fips = t.fips;

COMMENT ON TABLE mart.county_affordability_2024 IS
  'Study pool: one row per county with complete 2024 Zillow rents, ACS renter income and BLS unemployment. rent_to_renter_income_pct = 12 x mean 2024 ZORI / ACS median renter household income.';

-- 4. Quality log --------------------------------------------------------------
SELECT ops.log_check('integration', 'staging->mart', 'pool_is_empty', 'critical',
       CASE WHEN (SELECT count(*) FROM mart.county_affordability_2024) = 0 THEN 1 ELSE 0 END,
       'Stop: the join produced no counties.');
SELECT ops.log_check('integration', 'staging->mart', 'missing_key_measure_in_pool', 'critical',
       (SELECT count(*) FROM mart.county_affordability_2024
         WHERE zori_mean_2024 IS NULL OR median_renter_income IS NULL
            OR unemployment_rate_pct IS NULL OR rent_to_renter_income_pct IS NULL),
       'Stop: every pool county needs rent, income and unemployment.');
SELECT ops.log_check('integration', 'staging->mart', 'implausible_rent_to_income_ratio', 'critical',
       (SELECT count(*) FROM mart.county_affordability_2024
         WHERE rent_to_renter_income_pct NOT BETWEEN 5 AND 150),
       'Stop: a ratio outside 5-150% signals a unit error (e.g. monthly vs annual).');
SELECT ops.log_check('integration', 'staging->mart', 'zillow_complete_counties_without_acs', 'recoverable',
       (SELECT count(*) FROM mart.dim_county WHERE zillow_complete_2024 AND NOT in_acs),
       'Excluded: ACS 1-year estimates are published only for areas with 65,000+ people.');
SELECT ops.log_check('integration', 'staging->mart', 'acs_counties_without_complete_zillow', 'recoverable',
       (SELECT count(*) FROM mart.dim_county WHERE in_acs AND NOT zillow_complete_2024),
       'Excluded: no full year of Zillow asking rents to compare.');
SELECT ops.log_check('integration', 'staging->mart', 'complete_zillow_and_acs_but_no_bls', 'recoverable',
       (SELECT count(*) FROM mart.dim_county WHERE zillow_complete_2024 AND in_acs AND NOT in_bls),
       'Excluded: no unemployment rate for the county.');
SELECT ops.log_check('integration', 'staging->mart', 'connecticut_geography_mismatch', 'recoverable',
       (SELECT count(*) FROM mart.dim_county WHERE state_fips = '09' AND NOT (in_zillow AND in_acs AND in_bls)),
       'Excluded: ACS/BLS use 9 planning regions, Zillow the 8 former counties; no 1:1 FIPS match.');
SELECT ops.log_check('integration', 'staging->mart', 'puerto_rico_out_of_scope', 'info',
       (SELECT count(*) FROM staging.bls_county_2024 WHERE state_fips = '72')
     + (SELECT count(*) FROM staging.zillow_county WHERE state_fips = '72'),
       'Dropped at integration: the study covers the 50 states + DC.');
SELECT ops.log_check('integration', 'staging->mart', 'county_name_differs_between_sources', 'info',
       (SELECT count(*)
          FROM staging.zillow_county z
          JOIN staging.acs_county_2024 a USING (fips)
         WHERE regexp_replace(lower(replace(z.county_name, 'Saint ', 'St. ')), '[^a-z]', '', 'g')
            <> regexp_replace(lower(replace(a.county_name, 'Saint ', 'St. ')), '[^a-z]', '', 'g')),
       'Joined on FIPS, not on names, so spelling differences do not matter.');
SELECT ops.log_check('integration', 'staging->mart', 'pool_counties_low_reliability_acs', 'recoverable',
       (SELECT count(*) FROM mart.county_affordability_2024 WHERE NOT acs_estimates_reliable),
       'Kept in the pool but flagged (acs_estimates_reliable = false); excluded from the final shortlist.');
