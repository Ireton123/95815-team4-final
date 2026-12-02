"""Shared paths and settings for the pipeline.

Database credentials are never stored in the code. They are read from
environment variables (or from a local `.env` file, see `env.example`).
"""
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent

# Raw source snapshots that are committed to the repository.
RAW_DIR = REPO_ROOT / "data" / "raw"
ZILLOW_CSV = RAW_DIR / "zillow" / "County_zori_uc_sfrcondomfr_sm_month.csv"
ACS_JSON_DIR = RAW_DIR / "acs" / "raw_json"
ACS_MANIFEST = RAW_DIR / "acs" / "manifest.json"
BLS_XLSX = RAW_DIR / "bls" / "laucnty24.xlsx"

# The six ACS 2024 1-year detailed tables used by the project.
ACS_TABLES = ["B19013", "B25064", "B25070", "B25071", "B25072", "B25119"]
ACS_DATASET_URL = "https://api.census.gov/data/2024/acs/acs1"

SQL_DIR = REPO_ROOT / "sql"
OUTPUT_DIR = REPO_ROOT / "outputs"
TABLE_DIR = OUTPUT_DIR / "tables"
FIGURE_DIR = OUTPUT_DIR / "figures"

ANALYSIS_YEAR = 2024
