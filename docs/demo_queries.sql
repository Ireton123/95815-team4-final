-- =====================================================================
-- docs/demo_queries.sql
-- Queries for the video walkthrough (rubric C1 and C2). Run them one by one
-- in pgAdmin, DBeaver or psql after `python run_pipeline.py --reset`.
-- They show the data at every stage: raw -> staging -> mart (ready to serve),
-- with structure, sample records and quality issues.
-- =====================================================================

-- 0. The pipeline layers and how many rows each table holds -----------------
SELECT table_schema AS layer, table_name
  FROM information_schema.tables
 WHERE table_schema IN ('raw', 'staging', 'mart', 'ops')
 ORDER BY CASE table_schema WHEN 'raw' THEN 1 WHEN 'staging' THEN 2 WHEN 'mart' THEN 3 ELSE 4 END, table_name;

SELECT run_id, started_at, finished_at, status FROM ops.pipeline_run ORDER BY run_id DESC LIMIT 5;

-- 1. RAW: data exactly as delivered ------------------------------------------
-- Zillow: wide CSV, one text column per month (151 columns)
SELECT source_row, "RegionID", "RegionName", "State", "StateCodeFIPS", "MunicipalCodeFIPS",
       "2024-01-31", "2024-06-30", "2024-12-31", _source_file
  FROM raw.zillow_zori_county_wide ORDER BY source_row LIMIT 5;

-- ACS: one JSONB API response per table (semi-structured: header array + row arrays)
SELECT table_id, row_count, column_count, api_query,
       payload -> 0 AS header, payload -> 1 AS first_record
  FROM raw.acs_api_response ORDER BY table_id;

-- ACS: the official variable dictionary stored with each response
SELECT key AS variable, value ->> 'label' AS label
  FROM raw.acs_api_response, jsonb_each(variable_metadata -> 'variables')
 WHERE table_id = 'B25070' AND key LIKE 'B25070\_0%E' ORDER BY key;

-- BLS: every worksheet row, including the title, header and footer rows
SELECT * FROM raw.bls_laus_worksheet WHERE worksheet_row IN (1, 2, 3, 4, 3224, 3225, 3226) ORDER BY worksheet_row;

-- 2. STAGING: typed, validated, one table per source -------------------------
-- Zillow reshaped from wide to long (county x month), with a status per value
SELECT * FROM staging.zillow_rent_monthly WHERE fips = '42003' AND month >= '2024-01-01' ORDER BY month;
SELECT rent_status, count(*) FROM staging.zillow_rent_monthly
 WHERE extract(year FROM month) = 2024 GROUP BY rent_status;
SELECT complete_2024, count(*) FROM staging.zillow_county_2024 GROUP BY complete_2024;

-- ACS unnested from JSON inside PostgreSQL: one row per county x variable, with labels
SELECT fips, area_name, variable, variable_label, estimate, moe, value_status
  FROM staging.acs_estimate_long WHERE fips = '42003' AND table_id = 'B25070' ORDER BY variable;
SELECT fips, county_name, state_name, median_gross_rent, median_renter_income,
       rent_pct_income_median, pct_rent_burdened, pct_burdened_under35, rent_cv, rent_reliable
  FROM staging.acs_county_2024 ORDER BY fips LIMIT 5;

-- BLS county records only, typed, with FIPS kept as text (leading zeros)
SELECT * FROM staging.bls_county_2024 ORDER BY fips LIMIT 5;

-- 3. DATA QUALITY: every check, its severity, affected rows and handling -----
SELECT * FROM ops.v_quality_latest;

-- 4. MART (ready to serve): one row per county, all three sources combined ----
SELECT fips, county_name, state_abbr, in_zillow, zillow_complete_2024, in_acs, in_bls
  FROM mart.dim_county WHERE state_fips = '09' ORDER BY fips;     -- Connecticut geography mismatch

SELECT fips, county_name, state_abbr, zori_mean_2024, median_renter_income,
       rent_to_renter_income_pct, unemployment_rate_pct, quadrant, balance_score
  FROM mart.county_affordability_2024 WHERE fips = '42003';

SELECT * FROM mart.v_pool_summary;

-- 5. ANSWERS -----------------------------------------------------------------
SELECT * FROM mart.v_q1_lowest_rent_counties;
SELECT * FROM mart.v_q1_rent_change_summary;
SELECT * FROM mart.v_q1_monthly_trend;
SELECT * FROM mart.v_q2_summary;
SELECT * FROM mart.v_q2_cheap_rent_vs_affordability WHERE less_affordable_than_median;
SELECT * FROM mart.v_q3_quadrant_summary;
SELECT * FROM mart.v_q3_summary;
SELECT * FROM mart.v_q3_shortlist;
