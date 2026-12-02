-- =====================================================================
-- 20_staging_zillow.sql      raw.zillow_zori_county_wide  ->  staging
--
-- Outputs
--   staging.zillow_county           one row per accepted county (identifiers, metadata)
--   staging.zillow_rejected         source rows excluded from the clean tables, with the reason
--   staging.zillow_rent_monthly     one row per county-month (long format), all months 2015-2026
--   staging.zillow_county_2024      2024 summary per county (complete-year flag, mean, Jan/Dec, change)
-- Every check is written to ops.quality_log (source = 'zillow').
-- =====================================================================

DROP TABLE IF EXISTS staging.zillow_county_2024, staging.zillow_rent_monthly,
                     staging.zillow_rejected, staging.zillow_county CASCADE;

-- State FIPS -> postal abbreviation reference, used to cross-check Zillow's state fields.
CREATE TEMP TABLE ref_state (state_fips text PRIMARY KEY, state_abbr text NOT NULL) ON COMMIT DROP;
INSERT INTO ref_state VALUES
 ('01','AL'),('02','AK'),('04','AZ'),('05','AR'),('06','CA'),('08','CO'),('09','CT'),('10','DE'),
 ('11','DC'),('12','FL'),('13','GA'),('15','HI'),('16','ID'),('17','IL'),('18','IN'),('19','IA'),
 ('20','KS'),('21','KY'),('22','LA'),('23','ME'),('24','MD'),('25','MA'),('26','MI'),('27','MN'),
 ('28','MS'),('29','MO'),('30','MT'),('31','NE'),('32','NV'),('33','NH'),('34','NJ'),('35','NM'),
 ('36','NY'),('37','NC'),('38','ND'),('39','OH'),('40','OK'),('41','OR'),('42','PA'),('44','RI'),
 ('45','SC'),('46','SD'),('47','TN'),('48','TX'),('49','UT'),('50','VT'),('51','VA'),('53','WA'),
 ('54','WV'),('55','WI'),('56','WY'),('72','PR');

-- 1. One JSON document per raw row, after removing exact duplicate rows.
CREATE TEMP TABLE z_src ON COMMIT DROP AS
SELECT min(source_row) AS source_row, rec, count(*) AS copies
  FROM (SELECT source_row,
               to_jsonb(r) - 'source_row' - '_source_file' - '_source_sha256' - '_loaded_at' AS rec
          FROM raw.zillow_zori_county_wide r) s
 GROUP BY rec;

-- 2. Normalise identifiers (trim, case, zero-pad) and validate them.
CREATE TEMP TABLE z_meta ON COMMIT DROP AS
WITH t AS (
    SELECT source_row, rec,
           NULLIF(btrim(rec->>'RegionID'), '')          AS region_id_txt,
           NULLIF(btrim(rec->>'SizeRank'), '')          AS size_rank_txt,
           NULLIF(btrim(rec->>'RegionName'), '')        AS county_name,
           lower(NULLIF(btrim(rec->>'RegionType'), '')) AS region_type,
           upper(NULLIF(btrim(rec->>'StateName'), ''))  AS state_name_src,
           upper(NULLIF(btrim(rec->>'State'), ''))      AS state_src,
           NULLIF(btrim(rec->>'Metro'), '')             AS metro,
           NULLIF(btrim(rec->>'StateCodeFIPS'), '')     AS state_code_txt,
           NULLIF(btrim(rec->>'MunicipalCodeFIPS'), '') AS county_code_txt
      FROM z_src
), n AS (
    SELECT t.*,
           CASE WHEN region_id_txt  ~ '^\d{1,12}(\.0+)?$' THEN split_part(region_id_txt, '.', 1)::bigint END AS region_id,
           CASE WHEN size_rank_txt  ~ '^\d{1,9}(\.0+)?$'  THEN split_part(size_rank_txt, '.', 1)::integer END AS size_rank,
           CASE WHEN state_code_txt ~ '^\d{1,2}(\.0+)?$'  THEN lpad(split_part(state_code_txt, '.', 1), 2, '0') END AS state_fips,
           CASE WHEN county_code_txt ~ '^\d{1,3}(\.0+)?$' THEN lpad(split_part(county_code_txt, '.', 1), 3, '0') END AS county_code
      FROM t
), k AS (
    SELECT n.*, state_fips || county_code AS fips FROM n
)
SELECT k.*, s.state_abbr AS expected_state,
       count(*) OVER (PARTITION BY k.fips)      AS fips_rows,
       count(*) OVER (PARTITION BY k.region_id) AS region_rows,
       concat_ws('; ',
         CASE WHEN k.region_id IS NULL OR k.region_id <= 0             THEN 'invalid RegionID' END,
         CASE WHEN k.fips IS NULL OR k.county_code = '000'             THEN 'invalid FIPS components' END,
         CASE WHEN k.fips IS NOT NULL AND s.state_abbr IS NULL         THEN 'unknown state FIPS' END,
         CASE WHEN k.county_name IS NULL                               THEN 'missing county name' END,
         CASE WHEN k.region_type IS DISTINCT FROM 'county'             THEN 'unexpected RegionType' END,
         CASE WHEN k.state_src IS DISTINCT FROM s.state_abbr           THEN 'State does not match FIPS' END,
         CASE WHEN k.state_name_src IS DISTINCT FROM s.state_abbr      THEN 'StateName does not match FIPS' END
       ) AS id_problem
  FROM k LEFT JOIN ref_state s USING (state_fips);

-- Rows sharing a FIPS or RegionID conflict with each other: exclude all of them
-- (no arbitrary winner) and keep them for review in staging.zillow_rejected.
CREATE TABLE staging.zillow_rejected AS
SELECT source_row, fips, county_name, state_src AS state,
       concat_ws('; ', NULLIF(id_problem, ''),
                 CASE WHEN fips IS NOT NULL AND fips_rows > 1 THEN 'conflicting county FIPS rows' END,
                 CASE WHEN region_id IS NOT NULL AND region_rows > 1 THEN 'conflicting RegionID rows' END
       ) AS rejection_reason,
       rec AS source_record
  FROM z_meta
 WHERE id_problem <> '' OR (fips IS NOT NULL AND fips_rows > 1) OR (region_id IS NOT NULL AND region_rows > 1);

CREATE TABLE staging.zillow_county AS
SELECT fips, state_fips, county_code AS county_fips, county_name, expected_state AS state_abbr,
       metro, region_id, size_rank, source_row
  FROM z_meta m
 WHERE NOT EXISTS (SELECT 1 FROM staging.zillow_rejected r WHERE r.source_row = m.source_row);
ALTER TABLE staging.zillow_county ADD PRIMARY KEY (fips);

-- 3. Unpivot every YYYY-MM-DD column into county-month rows and classify each value.
CREATE TABLE staging.zillow_rent_monthly AS
WITH cells AS (
    SELECT c.fips, e.key::date AS month, e.value AS raw_value,
           NULLIF(btrim(e.value), '') AS value_txt
      FROM staging.zillow_county c
      JOIN z_meta m USING (source_row)
     CROSS JOIN LATERAL jsonb_each_text(m.rec) e
     WHERE e.key ~ '^\d{4}-\d{2}-\d{2}$'
), parsed AS (
    SELECT *, CASE WHEN length(value_txt) <= 64
                    AND value_txt ~ '^[+-]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d{1,2})?$'
                   THEN value_txt::numeric END AS num
      FROM cells
)
SELECT fips, month,
       CASE WHEN num > 0 THEN num END AS zori_usd,
       CASE WHEN value_txt IS NULL THEN 'missing'
            WHEN num IS NULL       THEN 'invalid_numeric'
            WHEN num <= 0          THEN 'nonpositive'
            ELSE 'valid' END       AS rent_status,
       raw_value
  FROM parsed;
ALTER TABLE staging.zillow_rent_monthly ADD PRIMARY KEY (fips, month);

-- Month-over-month change, used to flag (not delete) unusual jumps.
ALTER TABLE staging.zillow_rent_monthly ADD COLUMN mom_change_pct numeric;
UPDATE staging.zillow_rent_monthly t
   SET mom_change_pct = 100.0 * (t.zori_usd / p.zori_usd - 1)
  FROM staging.zillow_rent_monthly p
 WHERE p.fips = t.fips
   AND p.month = (date_trunc('month', t.month) - interval '1 day')::date
   AND p.zori_usd > 0 AND t.zori_usd IS NOT NULL;

-- 4. 2024 county summary. A county is in the 2024 panel only with all 12 valid months.
CREATE TABLE staging.zillow_county_2024 AS
SELECT fips,
       count(*)::int                                         AS months_in_file,
       count(zori_usd)::int                                  AS valid_months,
       (count(*) = 12 AND count(zori_usd) = 12)              AS complete_2024,
       avg(zori_usd)                                         AS zori_mean,
       min(zori_usd)                                         AS zori_min,
       max(zori_usd)                                         AS zori_max,
       max(zori_usd) FILTER (WHERE extract(month FROM month) = 1)  AS zori_jan,
       max(zori_usd) FILTER (WHERE extract(month FROM month) = 12) AS zori_dec,
       count(*) FILTER (WHERE abs(mom_change_pct) > 10)::int AS large_jump_months
  FROM staging.zillow_rent_monthly
 WHERE extract(year FROM month) = 2024
 GROUP BY fips;
ALTER TABLE staging.zillow_county_2024
    ADD PRIMARY KEY (fips),
    ADD COLUMN change_jan_dec_pct numeric;
UPDATE staging.zillow_county_2024
   SET zori_mean = CASE WHEN complete_2024 THEN zori_mean END,
       change_jan_dec_pct = CASE WHEN complete_2024 THEN 100.0 * (zori_dec / zori_jan - 1) END;

-- 5. Quality log --------------------------------------------------------------
SELECT ops.log_check('zillow', 'raw->staging', 'raw_table_empty', 'critical',
       CASE WHEN (SELECT count(*) FROM raw.zillow_zori_county_wide) = 0 THEN 1 ELSE 0 END,
       'Stop: no source rows were loaded.');
SELECT ops.log_check('zillow', 'raw->staging', 'missing_2024_month_columns', 'critical',
       12 - (SELECT count(DISTINCT month) FROM staging.zillow_rent_monthly WHERE extract(year FROM month) = 2024),
       'Stop: the file must contain all twelve 2024 month columns.');
SELECT ops.log_check('zillow', 'raw->staging', 'duplicate_county_month_key', 'critical',
       (SELECT count(*) - count(DISTINCT (fips, month)) FROM staging.zillow_rent_monthly),
       'Stop: each county-month must appear once (also enforced by the primary key).');
SELECT ops.log_check('zillow', 'raw->staging', 'exact_duplicate_rows', 'recoverable',
       (SELECT count(*) FROM raw.zillow_zori_county_wide) - (SELECT count(*) FROM z_src),
       'Keep one copy of identical rows.');
SELECT ops.log_check('zillow', 'raw->staging', 'rejected_invalid_or_conflicting_ids', 'recoverable',
       (SELECT count(*) FROM staging.zillow_rejected),
       'Exclude from clean tables; keep in staging.zillow_rejected with the reason.');
SELECT ops.log_check('zillow', 'raw->staging', 'missing_rent_values_all_months', 'recoverable',
       (SELECT count(*) FROM staging.zillow_rent_monthly WHERE rent_status = 'missing'),
       'Keep as NULL with rent_status = missing; no interpolation.');
SELECT ops.log_check('zillow', 'raw->staging', 'missing_rent_values_2024', 'recoverable',
       (SELECT count(*) FROM staging.zillow_rent_monthly WHERE rent_status = 'missing' AND extract(year FROM month) = 2024),
       'Keep as NULL; counties without 12 valid 2024 months are left out of the 2024 panel.');
SELECT ops.log_check('zillow', 'raw->staging', 'invalid_or_nonpositive_rent', 'recoverable',
       (SELECT count(*) FROM staging.zillow_rent_monthly WHERE rent_status IN ('invalid_numeric', 'nonpositive')),
       'Set to NULL and keep the original text in raw_value.');
SELECT ops.log_check('zillow', 'raw->staging', 'counties_incomplete_2024', 'recoverable',
       (SELECT count(*) FROM staging.zillow_county_2024 WHERE NOT complete_2024),
       'Excluded from the complete 2024 panel used for comparisons.');
SELECT ops.log_check('zillow', 'raw->staging', 'monthly_change_over_10pct_all_years', 'info',
       (SELECT count(*) FROM staging.zillow_rent_monthly WHERE abs(mom_change_pct) > 10),
       'Flag for review only; values are kept (a jump is not proof of an error).');
SELECT ops.log_check('zillow', 'raw->staging', 'monthly_change_over_10pct_2024', 'info',
       (SELECT count(*) FROM staging.zillow_rent_monthly WHERE abs(mom_change_pct) > 10 AND extract(year FROM month) = 2024),
       'Flag for review only; values are kept.');
SELECT ops.log_check('zillow', 'raw->staging', 'missing_metro_label', 'info',
       (SELECT count(*) FROM staging.zillow_county WHERE metro IS NULL),
       'Keep: metro label is optional for county analysis.');

COMMENT ON TABLE staging.zillow_rent_monthly IS 'Zillow ZORI county-month values (long format); NULL zori_usd = missing or unusable source value.';
COMMENT ON TABLE staging.zillow_county_2024 IS 'Zillow 2024 summary per county; complete_2024 = all twelve months valid.';
