"""Run the whole county rental-affordability pipeline, or part of it.

    python run_pipeline.py                 # all steps, in order
    python run_pipeline.py --reset         # drop the four schemas first, then run all steps
    python run_pipeline.py --from integrate
    python run_pipeline.py --only analysis_outputs
    python run_pipeline.py --list          # show the steps

Database connection: PG* environment variables or a .env file (see .env.example).
"""
from __future__ import annotations

import argparse
import sys
import time

from pipeline import analysis, config, ingest
from pipeline.db import Database, describe_target

# (step name, kind, target, quality source checked after the step)
STEPS = [
    ("setup",            "sql",    "00_setup.sql",          None),
    ("ingest_zillow",    "python", ingest.ingest_zillow,    None),
    ("ingest_acs",       "python", ingest.ingest_acs,       None),
    ("ingest_bls",       "python", ingest.ingest_bls,       None),
    ("staging_zillow",   "sql",    "20_staging_zillow.sql", "zillow"),
    ("staging_acs",      "sql",    "21_staging_acs.sql",    "acs"),
    ("staging_bls",      "sql",    "22_staging_bls.sql",    "bls"),
    ("integrate",        "sql",    "30_integrate.sql",      "integration"),
    ("analysis_views",   "sql",    "40_analysis_views.sql", None),
    ("analysis_outputs", "python", None,                    None),
]
STEP_NAMES = [s[0] for s in STEPS]

LAYER_TABLES = [
    ("raw", "raw.zillow_zori_county_wide"), ("raw", "raw.acs_api_response"), ("raw", "raw.bls_laus_worksheet"),
    ("staging", "staging.zillow_county"), ("staging", "staging.zillow_rent_monthly"),
    ("staging", "staging.zillow_county_2024"), ("staging", "staging.zillow_rejected"),
    ("staging", "staging.acs_estimate_long"), ("staging", "staging.acs_county_2024"),
    ("staging", "staging.bls_county_2024"),
    ("mart", "mart.dim_county"), ("mart", "mart.zillow_rent_monthly_2024"),
    ("mart", "mart.county_affordability_2024"),
]


def parse_args(argv):
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--reset", action="store_true", help="drop schemas raw, staging, mart and ops before running")
    p.add_argument("--from", dest="start", choices=STEP_NAMES, help="start at this step")
    p.add_argument("--to", dest="end", choices=STEP_NAMES, help="stop after this step")
    p.add_argument("--only", choices=STEP_NAMES, help="run a single step")
    p.add_argument("--list", action="store_true", help="list the steps and exit")
    return p.parse_args(argv)


def print_layer_counts(db: Database) -> None:
    existing = set(db.query(
        "SELECT table_schema || '.' || table_name AS t FROM information_schema.tables "
        "WHERE table_schema IN ('raw', 'staging', 'mart')")["t"])
    parts = [f"SELECT {i} AS ord, '{layer}' AS layer, '{table}' AS table_name, count(*) AS rows FROM {table}"
             for i, (layer, table) in enumerate(LAYER_TABLES) if table in existing]
    if parts:
        print("\nRows per table")
        counts = db.query("SELECT layer, table_name, rows FROM (" + " UNION ALL ".join(parts) + ") t ORDER BY ord")
        print(counts.to_string(index=False))


def main(argv=None) -> int:
    args = parse_args(argv if argv is not None else sys.argv[1:])
    if args.list:
        for i, (name, kind, target, check) in enumerate(STEPS, 1):
            label = target if isinstance(target, str) else (target.__name__ if target else "pipeline/analysis.py")
            print(f"{i:>2}. {name:<17} {kind:<6} {label}" + (f"   (quality gate: {check})" if check else ""))
        return 0

    if args.only:
        selected = [args.only]
    else:
        lo = STEP_NAMES.index(args.start) if args.start else 0
        hi = STEP_NAMES.index(args.end) if args.end else len(STEP_NAMES) - 1
        selected = STEP_NAMES[lo:hi + 1]

    print(f"Database: {describe_target()}")
    db = Database()
    print(f"Client:   {db.backend}")
    started = time.time()
    try:
        if args.reset:
            print("Resetting schemas raw, staging, mart, ops ...")
            db.execute("DROP SCHEMA IF EXISTS mart, staging, raw, ops CASCADE;")
        db.execute_file(config.SQL_DIR / "00_setup.sql")
        note = "steps: " + ",".join(selected)
        db.execute(f"INSERT INTO ops.pipeline_run (note) VALUES ('{note}');")
        run_id = db.scalar("SELECT ops.current_run()")
        print(f"Run id:   {run_id}\n")

        for name, kind, target, check in STEPS:
            if name not in selected or name == "setup":
                continue
            t0 = time.time()
            print(f"[{name}]")
            if kind == "sql":
                db.execute_file(config.SQL_DIR / target)
            elif name == "analysis_outputs":
                db.close()                      # analysis opens its own connection
                analysis.main()
                db = Database()
            else:
                target(db)
            if check:
                issues = db.query(
                    f"SELECT check_name, severity, affected_rows FROM ops.v_quality_latest "
                    f"WHERE source = '{check}' AND affected_rows > 0 AND severity <> 'info'")
                db.execute(f"SELECT ops.assert_no_critical('{check}');")
                print(f"  quality gate '{check}': passed"
                      + (f" ({len(issues)} recoverable issue types handled)" if len(issues) else ""))
            print(f"  done in {time.time() - t0:.1f}s")

        db.execute(f"UPDATE ops.pipeline_run SET finished_at = now(), status = 'succeeded' WHERE run_id = {run_id};")
        print_layer_counts(db)
        print(f"\nPipeline finished in {time.time() - started:.1f}s. "
              "Quality log: SELECT * FROM ops.v_quality_latest;  Results: outputs/")
        return 0
    except Exception as exc:  # report clearly, mark the run failed, exit non-zero
        print(f"\nPIPELINE STOPPED: {exc}", file=sys.stderr)
        try:
            db.close()
            db = Database()
            db.execute("UPDATE ops.pipeline_run SET finished_at = now(), status = 'failed' "
                       "WHERE run_id = ops.current_run() AND status = 'running';")
            failed = db.query("SELECT source, check_name, affected_rows, handling FROM ops.v_quality_latest "
                              "WHERE severity = 'critical' AND affected_rows > 0")
            if not failed.empty:
                print("\nFailed critical checks:\n" + failed.to_string(index=False), file=sys.stderr)
        except Exception:
            pass
        return 1
    finally:
        db.close()


if __name__ == "__main__":
    sys.exit(main())
