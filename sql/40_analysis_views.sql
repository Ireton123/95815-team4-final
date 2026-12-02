-- =====================================================================
-- 40_analysis_views.sql     mart views that answer the three project questions
--
-- Q1  Which counties had relatively low market rents in 2024, and how did
--     rental prices change throughout the year?
-- Q2  How does rental affordability vary once local income is considered?
--     Are counties with lower rents necessarily more affordable?
-- Q3  What is the relationship between rental affordability and
--     unemployment? Which counties combine affordable housing with low
--     unemployment?
-- All views read mart.county_affordability_2024 (the 739-county study pool)
-- or mart.zillow_rent_monthly_2024.
-- =====================================================================

-- Pool-level overview -------------------------------------------------------
CREATE OR REPLACE VIEW mart.v_pool_summary AS
SELECT count(*)                                                                    AS counties,
       count(DISTINCT state_abbr)                                                  AS states_incl_dc,
       round(percentile_cont(0.5) WITHIN GROUP (ORDER BY zori_mean_2024)::numeric, 2)            AS median_zori_2024,
       round(percentile_cont(0.5) WITHIN GROUP (ORDER BY median_renter_income)::numeric, 0)      AS median_renter_income,
       round(percentile_cont(0.5) WITHIN GROUP (ORDER BY rent_to_renter_income_pct)::numeric, 2) AS median_rent_to_income_pct,
       round(percentile_cont(0.5) WITHIN GROUP (ORDER BY unemployment_rate_pct)::numeric, 2)     AS median_unemployment_pct,
       count(*) FILTER (WHERE affordable_at_30pct)                                 AS counties_at_or_below_30pct,
       count(*) FILTER (WHERE NOT acs_estimates_reliable)                          AS counties_flagged_low_reliability
  FROM mart.county_affordability_2024;

-- Q1 ------------------------------------------------------------------------
CREATE OR REPLACE VIEW mart.v_q1_lowest_rent_counties AS
SELECT rent_rank, fips, county_name, state_abbr,
       zori_mean_2024, zori_jan_2024, zori_dec_2024, zori_change_pct_2024
  FROM mart.county_affordability_2024
 WHERE rent_rank <= 25
 ORDER BY rent_rank, fips;

CREATE OR REPLACE VIEW mart.v_q1_rent_change_summary AS
SELECT count(*)                                              AS counties,
       count(*) FILTER (WHERE zori_change_pct_2024 > 0)      AS counties_rent_rose,
       count(*) FILTER (WHERE zori_change_pct_2024 < 0)      AS counties_rent_fell,
       round(percentile_cont(0.25) WITHIN GROUP (ORDER BY zori_change_pct_2024)::numeric, 2) AS change_p25,
       round(percentile_cont(0.50) WITHIN GROUP (ORDER BY zori_change_pct_2024)::numeric, 2) AS change_median,
       round(percentile_cont(0.75) WITHIN GROUP (ORDER BY zori_change_pct_2024)::numeric, 2) AS change_p75,
       min(zori_change_pct_2024)                             AS change_min,
       max(zori_change_pct_2024)                             AS change_max
  FROM mart.county_affordability_2024;

-- Median monthly rent across the pool, and across the 25 cheapest counties.
CREATE OR REPLACE VIEW mart.v_q1_monthly_trend AS
SELECT m.month,
       round(percentile_cont(0.5) WITHIN GROUP (ORDER BY m.zori_usd)::numeric, 2) AS median_zori_all_pool,
       round((percentile_cont(0.5) WITHIN GROUP (ORDER BY m.zori_usd)
              FILTER (WHERE c.rent_rank <= 25))::numeric, 2)                         AS median_zori_25_cheapest,
       count(*)                                                                      AS counties
  FROM mart.zillow_rent_monthly_2024 m
  JOIN mart.county_affordability_2024 c USING (fips)
 GROUP BY m.month
 ORDER BY m.month;

-- Q2 ------------------------------------------------------------------------
-- Cheapest 100 counties by market rent, with where they land once income is considered.
CREATE OR REPLACE VIEW mart.v_q2_cheap_rent_vs_affordability AS
SELECT rent_rank, affordability_rank, affordability_rank - rent_rank AS rank_shift,
       fips, county_name, state_abbr, zori_mean_2024, median_renter_income,
       rent_to_renter_income_pct, affordable_at_30pct,
       (affordability_rank > (SELECT count(*) / 2 FROM mart.county_affordability_2024)) AS less_affordable_than_median
  FROM mart.county_affordability_2024
 WHERE rent_rank <= 100
 ORDER BY rent_rank;

CREATE OR REPLACE VIEW mart.v_q2_summary AS
WITH cheap AS (SELECT fips FROM mart.county_affordability_2024 WHERE rent_rank <= 100),
     aff   AS (SELECT fips FROM mart.county_affordability_2024 WHERE affordability_rank <= 100)
SELECT (SELECT count(*) FROM cheap JOIN aff USING (fips))                             AS overlap_100_cheapest_and_100_most_affordable,
       (SELECT count(*) FROM mart.v_q2_cheap_rent_vs_affordability WHERE less_affordable_than_median)
                                                                                      AS cheap100_less_affordable_than_median,
       (SELECT count(*) FROM mart.v_q2_cheap_rent_vs_affordability WHERE NOT affordable_at_30pct)
                                                                                      AS cheap100_above_30pct,
       round(corr(zori_mean_2024, median_renter_income)::numeric, 3)                  AS pearson_rent_vs_renter_income,
       round(corr(zori_mean_2024, rent_to_renter_income_pct)::numeric, 3)             AS pearson_rent_vs_ratio,
       round(corr(rent_to_renter_income_pct, acs_rent_pct_income_median)::numeric, 3) AS pearson_ratio_vs_acs_median_burden
  FROM mart.county_affordability_2024;

-- Q3 ------------------------------------------------------------------------
CREATE OR REPLACE VIEW mart.v_q3_quadrant_summary AS
SELECT quadrant,
       count(*)                                                                            AS counties,
       round(percentile_cont(0.5) WITHIN GROUP (ORDER BY rent_to_renter_income_pct)::numeric, 2) AS median_rent_to_income_pct,
       round(percentile_cont(0.5) WITHIN GROUP (ORDER BY unemployment_rate_pct)::numeric, 2)     AS median_unemployment_pct,
       round(percentile_cont(0.5) WITHIN GROUP (ORDER BY zori_mean_2024)::numeric, 2)            AS median_zori_2024
  FROM mart.county_affordability_2024
 GROUP BY quadrant
 ORDER BY quadrant;

-- Shortlist of 25 counties (the project's 20-30 county comparison set):
-- best balance score among counties whose ACS rent and income estimates are reliable.
CREATE OR REPLACE VIEW mart.v_q3_shortlist AS
SELECT row_number() OVER (ORDER BY balance_score DESC, rent_to_renter_income_pct, fips) AS shortlist_rank,
       fips, county_name, state_abbr, zori_mean_2024, median_renter_income,
       rent_to_renter_income_pct, unemployment_rate_pct, zori_change_pct_2024,
       pct_burdened_under35, balance_score, quadrant
  FROM mart.county_affordability_2024
 WHERE acs_estimates_reliable
 ORDER BY balance_score DESC, rent_to_renter_income_pct, fips
 LIMIT 25;

CREATE OR REPLACE VIEW mart.v_q3_summary AS
SELECT round(corr(rent_to_renter_income_pct, unemployment_rate_pct)::numeric, 3) AS pearson_ratio_vs_unemployment,
       round(corr(zori_mean_2024, unemployment_rate_pct)::numeric, 3)            AS pearson_rent_vs_unemployment,
       round(corr(median_renter_income, unemployment_rate_pct)::numeric, 3)      AS pearson_income_vs_unemployment,
       count(*) FILTER (WHERE quadrant LIKE 'A:%')                               AS counties_affordable_and_low_unemployment,
       count(*) FILTER (WHERE quadrant LIKE 'A:%' AND affordable_at_30pct)      AS of_which_at_or_below_30pct
  FROM mart.county_affordability_2024;
