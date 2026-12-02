# Rental affordability and employment across U.S. counties (2024)

95-815 Data Engineering, Fall 2026 Mini 2 — Section C2, Team 4
Jin Song, Like Cui, Wenjun Chen, Justin Jiahuei Liao (PM)

This repository holds **all code used in the project pipeline**: ingestion, cleaning, integration,
serving and analysis. One command rebuilds the whole PostgreSQL database from the committed source
files and regenerates every table and chart used in the report.

**Project questions**

| | Question |
|---|---|
| Q1 | Which counties had relatively low market rents in 2024, and how did rents change during the year? |
| Q2 | How does rental affordability vary once local income is considered? Are lower-rent counties necessarily more affordable? |
| Q3 | How does rental affordability relate to unemployment? Which counties combine affordable housing with low unemployment? |

---

## 1. Quick start

Requirements: Python 3.10+, a PostgreSQL 14+ database you can create schemas in (tested on PostgreSQL 16).

```bash
pip install -r requirements.txt
cp env.example .env           # then edit .env with your database host, user and password
python run_pipeline.py --reset
```

`--reset` drops and rebuilds the four project schemas (`raw`, `staging`, `mart`, `ops`); without it the
steps simply replace their own tables. A full run takes about 20 seconds and ends with a row count per
table. Results are written to `outputs/`.

Other ways to run it:

```bash
python run_pipeline.py --list                  # show the 10 steps
python run_pipeline.py --from integrate        # re-run from one step onward
python run_pipeline.py --only analysis_outputs # re-run a single step
```

Credentials are read only from environment variables / `.env` (`PGHOST`, `PGPORT`, `PGDATABASE`,
`PGUSER`, `PGPASSWORD`, `PGSSLMODE`). Nothing secret is stored in the repository. If no Python
PostgreSQL driver is installed, set `DB_BACKEND=psql` to run everything through the `psql` client.

---

## 2. What each file does (in run order)

| Order | File | What it does |
|---|---|---|
| — | `run_pipeline.py` | Runs the steps below in order, stops on any failed critical check, records the run in `ops.pipeline_run`. |
| 1 | `sql/00_setup.sql` | Creates schemas `raw`, `staging`, `mart`, `ops`, the quality log `ops.quality_log` and the helper functions `ops.log_check()` / `ops.assert_no_critical()`. |
| 2–4 | `pipeline/ingest.py` | **Ingestion.** Loads the three source files into `raw` unchanged: Zillow CSV → `raw.zillow_zori_county_wide` (all text), ACS API JSON → `raw.acs_api_response` (JSONB), BLS Excel → `raw.bls_laus_worksheet` (every worksheet row, as text). Records file name and SHA-256. |
| 5 | `sql/20_staging_zillow.sql` | **Cleaning (Zillow).** Validates IDs, reshapes 142 month columns into county-month rows, classifies each value (valid / missing / invalid), builds the 2024 county summary. |
| 6 | `sql/21_staging_acs.sql` | **Cleaning (ACS).** Unnests the JSON arrays inside PostgreSQL, matches values to headers and official labels, converts Census special codes to NULL, derives rent-burden shares and reliability (CV) flags. |
| 7 | `sql/22_staging_bls.sql` | **Cleaning (BLS).** Keeps only county rows, types the counts, checks labor-force arithmetic and the published rate. |
| 8 | `sql/30_integrate.sql` | **Integration + serving.** Joins the sources on five-digit county FIPS, builds `mart.county_affordability_2024` (one row per county) with the combined affordability measure, ranks, quadrant and balance score. |
| 9 | `sql/40_analysis_views.sql` | **Analysis views** in `mart` that answer Q1–Q3. |
| 10 | `pipeline/analysis.py` | Exports result tables (`outputs/tables/*.csv`), charts (`outputs/figures/*.png`) and `outputs/key_findings.md`. |
| opt. | `pipeline/fetch_acs_api.py` | Re-downloads the six ACS tables from the Census Data API (not needed for a normal run; the committed snapshot keeps results reproducible). |
| — | `pipeline/db.py`, `pipeline/config.py` | Database connection helper (psycopg / psycopg2 / psql) and shared paths. |
| — | `docs/demo_queries.sql` | Queries used in the video walkthrough to show each layer, sample records and the quality log. |

---

## 3. Pipeline and storage layers

```mermaid
flowchart LR
  Z[Zillow ZORI CSV] --> RZ[raw.zillow_zori_county_wide]
  A[Census ACS API JSON] --> RA[raw.acs_api_response JSONB]
  B[BLS LAUS Excel] --> RB[raw.bls_laus_worksheet]
  RZ --> SZ[staging.zillow_*]
  RA --> SA[staging.acs_*]
  RB --> SB[staging.bls_county_2024]
  SZ & SA & SB --> M[mart.county_affordability_2024]
  M --> V[mart.v_q1 / v_q2 / v_q3 views] --> O[outputs/ tables, figures, key findings]
  SZ & SA & SB & M -. quality checks .-> Q[ops.quality_log]
```

| Layer | Tables (rows after a full run) | Rule |
|---|---|---|
| `raw` | `zillow_zori_county_wide` (1,400), `acs_api_response` (6 JSON documents, 861 records each), `bls_laus_worksheet` (3,226) | Source records exactly as delivered; no rule that can drop a record. |
| `staging` | `zillow_county` (1,400), `zillow_rent_monthly` (198,800), `zillow_county_2024` (1,400), `zillow_rejected` (0), `acs_estimate_long` (39,100), `acs_county_2024` (850), `bls_county_2024` (3,221) | Typed and validated, one source per table, keys enforced. |
| `mart` | `dim_county` (3,151), `zillow_rent_monthly_2024` (10,224), `county_affordability_2024` (739) + Q1–Q3 views | Integrated, analysis-ready (serving layer). |
| `ops` | `pipeline_run`, `quality_log`, view `v_quality_latest` | Run history and data-quality log. |

---

## 4. Data sources (committed in `data/raw/`)

| Source | File(s) | Size | Used for |
|---|---|---|---|
| [Zillow Observed Rent Index](https://www.zillow.com/research/data/) (ZORI, smoothed, all homes + multifamily, county) | `zillow/County_zori_uc_sfrcondomfr_sm_month.csv` | 1,400 counties × 151 columns (Jan 2015 – Oct 2026) | Q1, Q2, Q3 – market asking rent |
| [Census ACS 2024 1-year API](https://api.census.gov/data/2024/acs/acs1/groups.html), tables B19013, B25064, B25070, B25071, B25072, B25119 | `acs/raw_json/*.json` (+ `*_metadata.json`, `manifest.json`) | 6 JSON responses, 861 county records each | Q2, Q3 – renter income, rent burden |
| [BLS LAUS county annual averages 2024](https://www.bls.gov/lau/tables.htm) | `bls/laucnty24.xlsx` | 3,226 worksheet rows (3,221 counties) | Q3 – unemployment rate |

---

## 5. Data quality: how problems are handled

Every check writes one row to `ops.quality_log` with its **severity**, the **number of records affected**
and the **handling decision** (see `outputs/tables/quality_log.csv`, or run `SELECT * FROM ops.v_quality_latest;`).

* **critical** – the data cannot be trusted. After each cleaning step `ops.assert_no_critical()` raises an
  error, `run_pipeline.py` stops before any downstream step, and the run is marked `failed`.
  Examples: duplicate county-month key, BLS labor force ≠ employed + unemployed, ACS burden categories not
  adding up, a rent-to-income ratio outside 5–150 % (unit error).
* **recoverable** – handled by a documented rule and the run continues. Examples: 5,764 missing Zillow
  values in 2024 kept as NULL (548 counties without a full year leave the 2024 panel); unpublished ACS cells
  kept as NULL; 9 unreliable ACS rent estimates flagged; Connecticut excluded because ACS/BLS use planning
  regions and Zillow uses former counties.
* **info** – facts recorded without a fix (e.g. 1,952 BLS county codes with leading zeros kept as text).

---

## 6. Key design choices

* **ELT inside PostgreSQL.** Python only moves files into `raw`; all cleaning, reshaping and integration is
  SQL, so every step can be inspected and re-run in the database.
* **Semi-structured data stays semi-structured in raw.** ACS responses are stored as JSONB and unnested in
  `21_staging_acs.sql` (header positions + official labels from the stored metadata).
* **County FIPS as text** is the only join key (names differ between sources); leading zeros are preserved.
* **Affordability measure (Zillow × ACS):** `rent_to_renter_income_pct = 12 × mean 2024 ZORI / ACS median
  renter household income`. It uses the market rent a new mover faces rather than sitting tenants' rent.
  30 % is used as the conventional affordability benchmark.
* **Complete-year rule:** a county enters the 2024 comparison only with all 12 valid Zillow months (no imputation).
* **Q3 balance score (0–100):** the average of a county's percentile positions on rent burden and on
  unemployment (lower is better on both). The 25-county shortlist uses only counties whose ACS rent and renter
  income estimates are reliable (coefficient of variation ≤ 0.15).

## 7. Changes since Milestone 2

* The three separate M2 notebooks (schemas `zillow_m2`, `acs_m2`, `bls_m2` in different databases) are now one
  reproducible pipeline with shared `raw` / `staging` / `mart` / `ops` schemas and one command to run it.
* ACS cleaning moved from pandas into SQL over the raw JSONB, so the API responses are stored untouched in the database.
* One quality log for all sources (`ops.quality_log`) with the same critical / recoverable / info rules.
* New integration and serving layer (`mart`) and the Q1–Q3 analysis views, tables and charts.
* No credentials in code: connection settings come from environment variables.

## 8. Outputs

| Path | Content |
|---|---|
| `outputs/key_findings.md` | All headline numbers for the report, generated from the database |
| `outputs/tables/*.csv` | Result tables for Q1–Q3, the full 739-county table, the quality log, Spearman correlations |
| `outputs/figures/*.png` | Q1 monthly trend, Q1 change distribution, Q2 rent vs affordability, Q3 rent burden vs unemployment |
