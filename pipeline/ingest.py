"""Ingestion: load each source file into the `raw` schema exactly as delivered.

Rules for the raw layer
  * every source value is stored as text (CSV/XLSX) or untouched JSONB (API responses)
  * no NOT NULL, CHECK or type rules that could silently drop a record
  * each table records the source file name and its SHA-256 for lineage
Re-running a step replaces that source's raw table with a fresh copy of the
same committed file, so the raw layer always mirrors data/raw/.

Usage:  python -m pipeline.ingest [zillow|acs|bls|all]
"""
from __future__ import annotations

import csv
import hashlib
import json
import sys
from pathlib import Path

from openpyxl import load_workbook

from . import config
from .db import Database


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _quote(identifier: str) -> str:
    return '"' + identifier.replace('"', '""') + '"'


# --------------------------------------------------------------------- Zillow
def ingest_zillow(db: Database) -> int:
    """Zillow ZORI county CSV -> raw.zillow_zori_county_wide (one text column per CSV column)."""
    path = config.ZILLOW_CSV
    with open(path, newline="", encoding="utf-8-sig") as handle:
        reader = csv.reader(handle)
        header = next(reader)
        rows = list(reader)
    if len(set(header)) != len(header):
        raise ValueError("Zillow CSV has duplicate column names; cannot build the raw table.")
    digest = _sha256(path)

    column_ddl = ",\n    ".join(f"{_quote(c)} text" for c in header)
    db.execute(f"""
        DROP TABLE IF EXISTS raw.zillow_zori_county_wide CASCADE;
        CREATE TABLE raw.zillow_zori_county_wide (
            source_row      integer PRIMARY KEY,   -- 1 = first data line of the CSV
            {column_ddl},
            _source_file    text NOT NULL,
            _source_sha256  text NOT NULL,
            _loaded_at      timestamptz NOT NULL DEFAULT now()
        );
        COMMENT ON TABLE raw.zillow_zori_county_wide IS
            'Zillow Observed Rent Index (ZORI, smoothed, all homes + multifamily), county level, wide format as downloaded. All values text.';
    """)
    columns = ["source_row", *header, "_source_file", "_source_sha256"]
    loaded = db.copy_rows(
        "raw.zillow_zori_county_wide", columns,
        ([i, *[v if v != "" else None for v in row], path.name, digest] for i, row in enumerate(rows, start=1)),
    )
    print(f"  raw.zillow_zori_county_wide: {loaded:,} rows x {len(header)} source columns")
    return loaded


# ------------------------------------------------------------------------ ACS
def ingest_acs(db: Database) -> int:
    """Census ACS API JSON responses -> raw.acs_api_response (one JSONB document per table)."""
    manifest = json.loads(config.ACS_MANIFEST.read_text(encoding="utf-8")) if config.ACS_MANIFEST.exists() else {}
    retrieved = manifest.get("retrieved_utc")
    db.execute("""
        DROP TABLE IF EXISTS raw.acs_api_response CASCADE;
        CREATE TABLE raw.acs_api_response (
            table_id           text PRIMARY KEY,
            api_query          text,
            retrieved_utc      timestamptz,
            source_file        text NOT NULL,
            source_sha256      text NOT NULL,
            metadata_file      text,
            metadata_sha256    text,
            row_count          integer,
            column_count       integer,
            payload            jsonb NOT NULL,   -- the API response, untouched: [header, row, row, ...]
            variable_metadata  jsonb,            -- official variable dictionary for the table
            _loaded_at         timestamptz NOT NULL DEFAULT now()
        );
        COMMENT ON TABLE raw.acs_api_response IS
            'Census ACS 2024 1-year API responses (semi-structured JSON arrays), one row per detailed table.';
    """)
    records = []
    for table in config.ACS_TABLES:
        payload_path = config.ACS_JSON_DIR / f"{table}.json"
        metadata_path = config.ACS_JSON_DIR / f"{table}_metadata.json"
        if not payload_path.exists():
            raise FileNotFoundError(f"Missing ACS response file: {payload_path}")
        payload_text = payload_path.read_text(encoding="utf-8")
        payload = json.loads(payload_text)
        metadata_text = metadata_path.read_text(encoding="utf-8") if metadata_path.exists() else None
        records.append([
            table,
            f"{config.ACS_DATASET_URL}?get=NAME,group({table})&for=county:*",
            retrieved,
            payload_path.name, _sha256(payload_path),
            metadata_path.name if metadata_text else None,
            _sha256(metadata_path) if metadata_text else None,
            len(payload) - 1, len(payload[0]),
            payload_text, metadata_text,
        ])
    columns = ["table_id", "api_query", "retrieved_utc", "source_file", "source_sha256",
               "metadata_file", "metadata_sha256", "row_count", "column_count",
               "payload", "variable_metadata"]
    loaded = db.copy_rows("raw.acs_api_response", columns, records)
    for r in records:
        print(f"  raw.acs_api_response[{r[0]}]: {r[7]:,} county records x {r[8]} fields")
    return loaded


# ------------------------------------------------------------------------ BLS
BLS_COLUMNS = ["laus_code", "state_fips", "county_fips", "area_name", "year",
               "labor_force", "employed", "unemployed", "unemployment_rate"]


def _cell_text(value):
    """Cell value as the text a person sees in Excel (4.0 -> '4', 2.6 -> '2.6')."""
    if value is None:
        return None
    if isinstance(value, float) and value.is_integer():
        return str(int(value))
    text = str(value)
    return text if text.strip() != "" else None


def ingest_bls(db: Database) -> int:
    """BLS LAUS 2024 county workbook -> raw.bls_laus_worksheet (every worksheet row, as text)."""
    path = config.BLS_XLSX
    workbook = load_workbook(path, read_only=True, data_only=True)
    sheet = workbook.worksheets[0]
    rows = []
    for row_number, row in enumerate(sheet.iter_rows(values_only=True), start=1):
        values = [_cell_text(v) for v in row]
        values = (values + [None] * len(BLS_COLUMNS))[: len(BLS_COLUMNS)]
        if any(row[len(BLS_COLUMNS):] or []):
            raise ValueError(f"BLS worksheet row {row_number} has data beyond column I.")
        rows.append([row_number, *values])
    workbook.close()
    digest = _sha256(path)
    db.execute(f"""
        DROP TABLE IF EXISTS raw.bls_laus_worksheet CASCADE;
        CREATE TABLE raw.bls_laus_worksheet (
            worksheet_row   integer PRIMARY KEY,   -- Excel row number, including title/header/footer rows
            {", ".join(f"{c} text" for c in BLS_COLUMNS)},
            _source_file    text NOT NULL,
            _sheet_name     text NOT NULL,
            _source_sha256  text NOT NULL,
            _loaded_at      timestamptz NOT NULL DEFAULT now()
        );
        COMMENT ON TABLE raw.bls_laus_worksheet IS
            'BLS LAUS county annual averages 2024 (laucnty24.xlsx), every worksheet row as text.';
    """)
    columns = ["worksheet_row", *BLS_COLUMNS, "_source_file", "_sheet_name", "_source_sha256"]
    loaded = db.copy_rows("raw.bls_laus_worksheet", columns,
                          ([*r, path.name, sheet.title, digest] for r in rows))
    print(f"  raw.bls_laus_worksheet: {loaded:,} worksheet rows x {len(BLS_COLUMNS)} columns")
    return loaded


STEPS = {"zillow": ingest_zillow, "acs": ingest_acs, "bls": ingest_bls}


def main(argv=None) -> None:
    targets = (argv or sys.argv[1:]) or ["all"]
    names = list(STEPS) if targets == ["all"] else targets
    with Database() as db:
        for name in names:
            print(f"Ingesting {name} ...")
            STEPS[name](db)


if __name__ == "__main__":
    main()
