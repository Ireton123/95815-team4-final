"""OPTIONAL: re-download the six ACS tables from the Census Data API.

The pipeline itself runs on the committed snapshot in data/raw/acs/raw_json/
(retrieved 2026-11-18) so results are reproducible. Run this script only to
refresh that snapshot. It saves each API response byte-for-byte, plus the
official variable dictionary and a manifest.

    python -m pipeline.fetch_acs_api                 # writes to data/raw/acs/raw_json/
    python -m pipeline.fetch_acs_api --out some/dir  # writes somewhere else

A Census API key is optional for this volume of requests; if you have one,
set CENSUS_API_KEY in the environment (it is never written to disk).
"""
from __future__ import annotations

import argparse
import json
import os
from datetime import datetime, timezone
from pathlib import Path

import requests

from . import config


def fetch(out_dir: Path) -> dict:
    out_dir.mkdir(parents=True, exist_ok=True)
    key = os.getenv("CENSUS_API_KEY")
    results = []
    for table in config.ACS_TABLES:
        params = {"get": f"NAME,group({table})", "for": "county:*"}
        if key:
            params["key"] = key
        response = requests.get(config.ACS_DATASET_URL, params=params, timeout=60)
        response.raise_for_status()
        payload = response.json()                      # validates that the body is JSON
        if not isinstance(payload, list) or not payload or not isinstance(payload[0], list):
            raise ValueError(f"{table}: unexpected response shape")
        (out_dir / f"{table}.json").write_bytes(response.content)

        meta = requests.get(f"{config.ACS_DATASET_URL}/groups/{table}.json", timeout=60)
        meta.raise_for_status()
        meta.json()
        (out_dir / f"{table}_metadata.json").write_bytes(meta.content)

        results.append({"table": table, "rows": len(payload) - 1, "columns": len(payload[0])})
        print(f"  {table}: {len(payload) - 1} county records x {len(payload[0])} fields")

    manifest = {
        "retrieved_utc": datetime.now(timezone.utc).isoformat(),
        "dataset": config.ACS_DATASET_URL,
        "results": results,
    }
    (out_dir.parent / "manifest.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")
    return manifest


def main() -> None:
    parser = argparse.ArgumentParser(description="Download the ACS 2024 1-year tables used by the project.")
    parser.add_argument("--out", type=Path, default=config.ACS_JSON_DIR, help="output folder for the JSON files")
    args = parser.parse_args()
    fetch(args.out)


if __name__ == "__main__":
    main()
