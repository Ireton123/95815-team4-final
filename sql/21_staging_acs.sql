-- =====================================================================
-- 21_staging_acs.sql      raw.acs_api_response (JSONB)  ->  staging
--
-- The Census API returns each table as a JSON array of arrays:
--   [ [header...], [row...], [row...], ... ]
-- This script unnests those arrays inside PostgreSQL, matches every value
-- to its header name, and attaches the official variable label from the
-- stored metadata document.
--
-- Outputs
--   staging.acs_estimate_long   one row per county x ACS variable (estimate + margin of error + label)
--   staging.acs_county_2024     one row per county, the measures used by the project + derived shares
-- Every check is written to ops.quality_log (source = 'acs').
-- =====================================================================

DROP TABLE IF EXISTS staging.acs_county_2024, staging.acs_estimate_long CASCADE;

-- Documented Census special values (e.g. -666666666 = estimate could not be computed).
CREATE TEMP TABLE acs_special (code text PRIMARY KEY) ON COMMIT DROP;
INSERT INTO acs_special VALUES ('-999999999'), ('-888888888'), ('-666666666'),
                               ('-555555555'), ('-333333333'), ('-222222222');

-- 1. Header positions per table (0-based, as used by the ->> operator).
CREATE TEMP TABLE acs_hdr ON COMMIT DROP AS
SELECT r.table_id, (h.pos - 1)::int AS idx, h.col
  FROM raw.acs_api_response r
 CROSS JOIN LATERAL jsonb_array_elements_text(r.payload -> 0) WITH ORDINALITY AS h(col, pos);

CREATE TEMP TABLE acs_idpos ON COMMIT DROP AS
SELECT table_id,
       min(idx) FILTER (WHERE col = 'NAME')   AS name_idx,
       min(idx) FILTER (WHERE col = 'GEO_ID') AS geo_idx,
       min(idx) FILTER (WHERE col = 'state')  AS state_idx,
       min(idx) FILTER (WHERE col = 'county') AS county_idx,
       count(*) - count(DISTINCT col)          AS duplicate_header_names
  FROM acs_hdr
 GROUP BY table_id;

-- 2. One row per county record per table, with its identifiers.
CREATE TEMP TABLE acs_row ON COMMIT DROP AS
SELECT r.table_id, (x.pos - 1)::int AS row_num, x.rec,
       x.rec ->> p.name_idx   AS area_name,
       x.rec ->> p.geo_idx    AS geo_id,
       x.rec ->> p.state_idx  AS state_fips,
       x.rec ->> p.county_idx AS county_fips,
       (x.rec ->> p.state_idx) || (x.rec ->> p.county_idx) AS fips
  FROM raw.acs_api_response r
  JOIN acs_idpos p USING (table_id)
 CROSS JOIN LATERAL jsonb_array_elements(r.payload) WITH ORDINALITY AS x(rec, pos)
 WHERE x.pos > 1;

-- 3. Long format: estimate (E) and margin of error (M) side by side.
CREATE TEMP TABLE acs_cell ON COMMIT DROP AS
SELECT w.table_id, w.fips, w.state_fips, w.county_fips, w.area_name, w.geo_id,
       left(h.col, length(h.col) - 1) AS variable,
       right(h.col, 1)                AS kind,          -- 'E' or 'M'
       w.rec ->> h.idx                AS value_txt
  FROM acs_row w
  JOIN acs_hdr h ON h.table_id = w.table_id
 WHERE h.col ~ '^B\d{5}_\d{3}[EM]$';

CREATE TABLE staging.acs_estimate_long AS
SELECT c.fips, c.state_fips, c.county_fips, c.area_name, c.geo_id, c.table_id, c.variable,
       r.variable_metadata -> 'variables' -> (c.variable || 'E') ->> 'label' AS variable_label,
       max(c.value_txt) FILTER (WHERE kind = 'E') AS estimate_raw,
       max(c.value_txt) FILTER (WHERE kind = 'M') AS moe_raw
  FROM acs_cell c
  JOIN raw.acs_api_response r USING (table_id)
 WHERE c.state_fips <> '72'                                   -- Puerto Rico is outside the study area
 GROUP BY c.fips, c.state_fips, c.county_fips, c.area_name, c.geo_id, c.table_id, c.variable,
          r.variable_metadata -> 'variables' -> (c.variable || 'E') ->> 'label';

ALTER TABLE staging.acs_estimate_long
    ADD COLUMN estimate numeric,
    ADD COLUMN moe      numeric,
    ADD COLUMN value_status text;
UPDATE staging.acs_estimate_long
   SET estimate = CASE WHEN estimate_raw ~ '^-?\d+(\.\d+)?$' AND estimate_raw NOT IN (SELECT code FROM acs_special)
                       THEN estimate_raw::numeric END,
       moe      = CASE WHEN moe_raw ~ '^-?\d+(\.\d+)?$' AND moe_raw NOT IN (SELECT code FROM acs_special)
                       THEN moe_raw::numeric END,
       value_status = CASE WHEN estimate_raw IS NULL                      THEN 'not_published'
                           WHEN estimate_raw IN (SELECT code FROM acs_special) THEN 'special_code'
                           WHEN estimate_raw !~ '^-?\d+(\.\d+)?$'          THEN 'invalid_numeric'
                           ELSE 'valid' END;
ALTER TABLE staging.acs_estimate_long ADD PRIMARY KEY (fips, variable);

-- 4. County table: one row per county, named measures + derived shares.
CREATE TABLE staging.acs_county_2024 AS
WITH w AS (
    SELECT fips,
           min(state_fips)  AS state_fips,
           min(county_fips) AS county_fips,
           min(area_name)   AS area_name,
           max(estimate) FILTER (WHERE variable = 'B25064_001') AS median_gross_rent,
           max(moe)      FILTER (WHERE variable = 'B25064_001') AS median_gross_rent_moe,
           max(estimate) FILTER (WHERE variable = 'B19013_001') AS median_hh_income,
           max(moe)      FILTER (WHERE variable = 'B19013_001') AS median_hh_income_moe,
           max(estimate) FILTER (WHERE variable = 'B25119_003') AS median_renter_income,
           max(moe)      FILTER (WHERE variable = 'B25119_003') AS median_renter_income_moe,
           max(estimate) FILTER (WHERE variable = 'B25119_002') AS median_owner_income,
           max(estimate) FILTER (WHERE variable = 'B25071_001') AS rent_pct_income_median,
           max(moe)      FILTER (WHERE variable = 'B25071_001') AS rent_pct_income_median_moe,
           -- B25070 gross rent as % of income (renter households)
           max(estimate) FILTER (WHERE variable = 'B25070_001') AS renter_households,
           max(estimate) FILTER (WHERE variable = 'B25070_011') AS b25070_not_computed,
           sum(estimate) FILTER (WHERE variable IN ('B25070_007','B25070_008','B25070_009','B25070_010')) AS b25070_30plus,
           max(estimate) FILTER (WHERE variable = 'B25070_010') AS b25070_50plus,
           sum(estimate) FILTER (WHERE variable BETWEEN 'B25070_002' AND 'B25070_011') AS b25070_category_sum,
           -- B25072 rent burden by age of householder (15-24: 002-008, 25-34: 009-015)
           max(estimate) FILTER (WHERE variable = 'B25072_002') AS a1524_total,
           max(estimate) FILTER (WHERE variable = 'B25072_008') AS a1524_nc,
           sum(estimate) FILTER (WHERE variable IN ('B25072_006','B25072_007')) AS a1524_30plus,
           max(estimate) FILTER (WHERE variable = 'B25072_009') AS a2534_total,
           max(estimate) FILTER (WHERE variable = 'B25072_015') AS a2534_nc,
           sum(estimate) FILTER (WHERE variable IN ('B25072_013','B25072_014')) AS a2534_30plus
      FROM staging.acs_estimate_long
     GROUP BY fips
)
SELECT fips, state_fips, county_fips,
       split_part(area_name, ', ', 1) AS county_name,
       split_part(area_name, ', ', 2) AS state_name,
       median_gross_rent, median_gross_rent_moe,
       median_hh_income, median_hh_income_moe,
       median_renter_income, median_renter_income_moe, median_owner_income,
       rent_pct_income_median, rent_pct_income_median_moe,
       renter_households,
       round(100 * b25070_30plus / NULLIF(renter_households - b25070_not_computed, 0), 2) AS pct_rent_burdened,
       round(100 * b25070_50plus / NULLIF(renter_households - b25070_not_computed, 0), 2) AS pct_severely_burdened,
       round(100 * a1524_30plus / NULLIF(a1524_total - a1524_nc, 0), 2)                   AS pct_burdened_age15_24,
       round(100 * a2534_30plus / NULLIF(a2534_total - a2534_nc, 0), 2)                   AS pct_burdened_age25_34,
       round(100 * (a1524_30plus + a2534_30plus)
                 / NULLIF((a1524_total - a1524_nc) + (a2534_total - a2534_nc), 0), 2)     AS pct_burdened_under35,
       round((median_gross_rent_moe / 1.645) / NULLIF(median_gross_rent, 0), 4)          AS rent_cv,
       round((median_renter_income_moe / 1.645) / NULLIF(median_renter_income, 0), 4)    AS renter_income_cv,
       b25070_category_sum
  FROM w;
ALTER TABLE staging.acs_county_2024
    ADD PRIMARY KEY (fips),
    ADD COLUMN rent_reliable boolean,
    ADD COLUMN renter_income_reliable boolean;
-- Coefficient of variation <= 0.15 is the common rule of thumb for a reliable ACS estimate.
UPDATE staging.acs_county_2024
   SET rent_reliable = rent_cv <= 0.15,
       renter_income_reliable = renter_income_cv <= 0.15;

-- 5. Quality log --------------------------------------------------------------
SELECT ops.log_check('acs', 'raw->staging', 'tables_loaded_not_6', 'critical',
       abs(6 - (SELECT count(*) FROM raw.acs_api_response)),
       'Stop: all six ACS tables are required.');
SELECT ops.log_check('acs', 'raw->staging', 'invalid_fips', 'critical',
       (SELECT count(*) FROM acs_row WHERE fips IS NULL OR fips !~ '^\d{5}$'),
       'Stop: every record needs a five-digit county FIPS join key.');
SELECT ops.log_check('acs', 'raw->staging', 'duplicate_fips_within_table', 'critical',
       (SELECT count(*) - count(DISTINCT (table_id, fips)) FROM acs_row),
       'Stop: each table must have one record per county.');
SELECT ops.log_check('acs', 'raw->staging', 'b25070_categories_not_equal_total', 'critical',
       (SELECT count(*) FROM staging.acs_county_2024 WHERE b25070_category_sum <> renter_households),
       'Stop: burden categories must add up to the published renter total.');
SELECT ops.log_check('acs', 'raw->staging', 'derived_share_outside_0_100', 'critical',
       (SELECT count(*) FROM staging.acs_county_2024
         WHERE NOT (coalesce(pct_rent_burdened, 0)    BETWEEN 0 AND 100
                AND coalesce(pct_severely_burdened, 0) BETWEEN 0 AND 100
                AND coalesce(pct_burdened_under35, 0)  BETWEEN 0 AND 100)),
       'Stop: a percentage outside 0-100 means a formula or source error.');
SELECT ops.log_check('acs', 'raw->staging', 'puerto_rico_records_excluded', 'info',
       (SELECT count(*) FROM acs_row WHERE state_fips = '72'),
       'Excluded by project scope (50 states + DC); still preserved in raw JSONB.');
SELECT ops.log_check('acs', 'raw->staging', 'duplicate_header_names', 'info',
       (SELECT sum(duplicate_header_names) FROM acs_idpos)::bigint,
       'API repeats NAME; the first occurrence is used, raw keeps both.');
SELECT ops.log_check('acs', 'raw->staging', 'estimates_not_published', 'recoverable',
       (SELECT count(*) FROM staging.acs_estimate_long WHERE value_status = 'not_published'),
       'Keep as NULL (Census did not publish the cell for that county).');
SELECT ops.log_check('acs', 'raw->staging', 'special_negative_codes', 'recoverable',
       (SELECT count(*) FROM staging.acs_estimate_long WHERE value_status = 'special_code'),
       'Convert documented Census special values to NULL; never treat them as dollars.');
SELECT ops.log_check('acs', 'raw->staging', 'invalid_numeric_values', 'recoverable',
       (SELECT count(*) FROM staging.acs_estimate_long WHERE value_status = 'invalid_numeric'),
       'Set to NULL; original text kept in estimate_raw.');
SELECT ops.log_check('acs', 'raw->staging', 'b25070_counties_without_detail', 'recoverable',
       (SELECT count(*) FROM staging.acs_county_2024 WHERE renter_households IS NULL),
       'Keep the county; burden shares stay NULL.');
SELECT ops.log_check('acs', 'raw->staging', 'missing_under35_burden_detail', 'recoverable',
       (SELECT count(*) FROM staging.acs_county_2024 WHERE pct_burdened_under35 IS NULL),
       'Keep NULL where Census did not publish B25072 age detail.');
SELECT ops.log_check('acs', 'raw->staging', 'missing_renter_income', 'recoverable',
       (SELECT count(*) FROM staging.acs_county_2024 WHERE median_renter_income IS NULL),
       'Keep NULL; such counties cannot get a rent-to-income ratio.');
SELECT ops.log_check('acs', 'raw->staging', 'unreliable_median_rent_cv_over_015', 'recoverable',
       (SELECT count(*) FROM staging.acs_county_2024 WHERE NOT rent_reliable),
       'Keep and flag rent_reliable = false.');
SELECT ops.log_check('acs', 'raw->staging', 'unreliable_renter_income_cv_over_015', 'recoverable',
       (SELECT count(*) FROM staging.acs_county_2024 WHERE NOT renter_income_reliable),
       'Keep and flag renter_income_reliable = false.');

ALTER TABLE staging.acs_county_2024 DROP COLUMN b25070_category_sum;
COMMENT ON TABLE staging.acs_estimate_long IS 'ACS 2024 1-year estimates and MOEs, one row per county x variable, with official labels.';
COMMENT ON TABLE staging.acs_county_2024 IS 'ACS 2024 county measures used by the project (50 states + DC).';
