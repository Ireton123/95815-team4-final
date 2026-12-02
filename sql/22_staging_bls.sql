-- =====================================================================
-- 22_staging_bls.sql      raw.bls_laus_worksheet  ->  staging.bls_county_2024
--
-- The worksheet mixes a title row, a header row, 3,221 county rows and
-- footer rows. Only rows whose LAUS code looks like a county series
-- (CN + 13 digits) become county records; the rest stay in raw.
-- Every check is written to ops.quality_log (source = 'bls').
-- =====================================================================

DROP TABLE IF EXISTS staging.bls_county_2024 CASCADE;

CREATE TEMP TABLE bls_rows ON COMMIT DROP AS
SELECT r.*, coalesce(btrim(r.laus_code) ~ '^CN\d{13}$', false) AS is_county_row
  FROM raw.bls_laus_worksheet r;

CREATE TEMP TABLE bls_typed ON COMMIT DROP AS
SELECT lpad(btrim(state_fips), 2, '0') || lpad(btrim(county_fips), 3, '0') AS fips,
       CASE WHEN btrim(year) ~ '^\d{4}$' THEN btrim(year)::int END                    AS year,
       lpad(btrim(state_fips), 2, '0')                                               AS state_fips,
       lpad(btrim(county_fips), 3, '0')                                              AS county_fips,
       btrim(area_name)                                                              AS area_name,
       NULLIF(btrim(split_part(area_name, ', ', 2)), '')                             AS state_abbr,
       btrim(laus_code)                                                              AS laus_code,
       CASE WHEN replace(btrim(labor_force), ',', '') ~ '^\d+$' THEN replace(btrim(labor_force), ',', '')::bigint END AS labor_force,
       CASE WHEN replace(btrim(employed), ',', '')    ~ '^\d+$' THEN replace(btrim(employed), ',', '')::bigint    END AS employed,
       CASE WHEN replace(btrim(unemployed), ',', '')  ~ '^\d+$' THEN replace(btrim(unemployed), ',', '')::bigint  END AS unemployed,
       CASE WHEN btrim(unemployment_rate) ~ '^\d+(\.\d+)?$' THEN btrim(unemployment_rate)::numeric(5, 1) END AS unemployment_rate_pct,
       worksheet_row
  FROM bls_rows
 WHERE is_county_row;

-- Quality checks are computed before the clean table is created so that a
-- failing check is logged with its count (the table constraints below would
-- otherwise stop the script first).
SELECT ops.log_check('bls', 'raw->staging', 'missing_required_values', 'critical',
       (SELECT count(*) FROM bls_typed
         WHERE fips IS NULL OR year IS NULL OR area_name IS NULL OR labor_force IS NULL
            OR employed IS NULL OR unemployed IS NULL OR unemployment_rate_pct IS NULL),
       'Stop: never impute required counts or identifiers.');
SELECT ops.log_check('bls', 'raw->staging', 'invalid_fips_or_laus_code', 'critical',
       (SELECT count(*) FROM bls_typed
         WHERE fips !~ '^\d{5}$' OR substr(laus_code, 3, 5) <> fips),
       'Stop: FIPS must be five digits and match the LAUS series code.');
SELECT ops.log_check('bls', 'raw->staging', 'duplicate_county_year', 'critical',
       (SELECT count(*) - count(DISTINCT (fips, year)) FROM bls_typed),
       'Stop: never pick an arbitrary duplicate.');
SELECT ops.log_check('bls', 'raw->staging', 'invalid_metric_values', 'critical',
       (SELECT count(*) FROM bls_typed
         WHERE labor_force <= 0 OR employed < 0 OR unemployed < 0
            OR unemployment_rate_pct NOT BETWEEN 0 AND 100),
       'Stop on non-positive labor force, negative counts or a rate outside 0-100.');
SELECT ops.log_check('bls', 'raw->staging', 'labor_force_not_employed_plus_unemployed', 'critical',
       (SELECT count(*) FROM bls_typed WHERE employed + unemployed <> labor_force),
       'Stop: labor force must equal employed + unemployed.');
SELECT ops.log_check('bls', 'raw->staging', 'rate_does_not_match_counts', 'critical',
       (SELECT count(*) FROM bls_typed
         WHERE round(100.0 * unemployed / NULLIF(labor_force, 0), 1) <> unemployment_rate_pct),
       'Stop: published rate must equal unemployed / labor force, rounded half-up to 0.1.');
SELECT ops.log_check('bls', 'raw->staging', 'unexpected_year', 'critical',
       (SELECT count(*) FROM bls_typed WHERE year <> 2024),
       'Stop: every county row must be the 2024 annual average.');
SELECT ops.log_check('bls', 'raw->staging', 'worksheet_layout_rows', 'recoverable',
       (SELECT count(*) FROM bls_rows WHERE NOT is_county_row),
       'Title, header, blank and footer rows stay in raw only.');
SELECT ops.log_check('bls', 'raw->staging', 'county_code_with_leading_zero', 'info',
       (SELECT count(*) FROM bls_typed WHERE county_fips LIKE '0%'),
       'FIPS kept as text so leading zeros survive the join.');
SELECT ops.log_check('bls', 'raw->staging', 'puerto_rico_municipios', 'info',
       (SELECT count(*) FROM bls_typed WHERE state_fips = '72'),
       'Kept in staging; dropped at integration (outside the 50 states + DC scope).');

CREATE TABLE staging.bls_county_2024 (
    fips                   text     PRIMARY KEY CHECK (fips ~ '^\d{5}$'),
    year                   integer  NOT NULL,
    state_fips             text     NOT NULL,
    county_fips            text     NOT NULL,
    area_name              text     NOT NULL,
    state_abbr             text,
    laus_code              text     NOT NULL,
    labor_force            bigint   NOT NULL CHECK (labor_force > 0),
    employed               bigint   NOT NULL CHECK (employed >= 0),
    unemployed             bigint   NOT NULL CHECK (unemployed >= 0),
    unemployment_rate_pct  numeric(5, 1) NOT NULL CHECK (unemployment_rate_pct BETWEEN 0 AND 100),
    worksheet_row          integer  NOT NULL,
    CHECK (labor_force = employed + unemployed)
);

-- Insert only if no critical check failed (otherwise the caller stops the run).
INSERT INTO staging.bls_county_2024
SELECT fips, year, state_fips, county_fips, area_name, state_abbr, laus_code,
       labor_force, employed, unemployed, unemployment_rate_pct, worksheet_row
  FROM bls_typed
 WHERE NOT EXISTS (SELECT 1 FROM ops.quality_log
                    WHERE run_id = ops.current_run() AND source = 'bls'
                      AND severity = 'critical' AND affected_rows > 0)
 ORDER BY fips;

COMMENT ON TABLE staging.bls_county_2024 IS 'BLS LAUS 2024 annual averages, one row per county or county-equivalent (incl. Puerto Rico).';
