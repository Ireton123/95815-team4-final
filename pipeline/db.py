"""Small PostgreSQL helper used by every pipeline step.

Connection settings come from the standard libpq environment variables:
PGHOST, PGPORT, PGDATABASE, PGUSER, PGPASSWORD and PGSSLMODE. If a `.env`
file exists in the repository root it is loaded first (python-dotenv).

Three interchangeable back ends are supported, chosen with DB_BACKEND:
  * psycopg   - psycopg 3 (default when installed)
  * psycopg2  - psycopg2 / psycopg2-binary
  * psql      - the `psql` command-line client (no Python driver needed)
`auto` (the default) picks the first one that is available.

Each call to `execute()` runs one SQL script as a single transaction, so a
failing script leaves the database exactly as it was before the script.
"""
from __future__ import annotations

import csv
import io
import os
import re
import shutil
import subprocess
import tempfile
from decimal import Decimal
from typing import Iterable, Sequence

import pandas as pd

from .config import REPO_ROOT

try:  # optional: read credentials from a local .env file
    from dotenv import load_dotenv

    load_dotenv(REPO_ROOT / ".env")
except ImportError:  # pragma: no cover - python-dotenv is optional
    pass

_NUMERIC_TEXT = re.compile(r"^-?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d+)?$")
_LEADING_ZERO = re.compile(r"^0\d")


def _connection_kwargs() -> dict:
    """Connection settings taken from PG* environment variables."""
    kwargs = {
        "host": os.getenv("PGHOST", "localhost"),
        "port": os.getenv("PGPORT", "5432"),
        "dbname": os.getenv("PGDATABASE", "postgres"),
        "user": os.getenv("PGUSER", "postgres"),
        "sslmode": os.getenv("PGSSLMODE", "prefer"),
        "connect_timeout": os.getenv("PGCONNECT_TIMEOUT", "20"),
    }
    password = os.getenv("PGPASSWORD")
    if password:
        kwargs["password"] = password
    return kwargs


def describe_target() -> str:
    """Human-readable connection target (never includes the password)."""
    k = _connection_kwargs()
    return f"{k['user']}@{k['host']}:{k['port']}/{k['dbname']} (sslmode={k['sslmode']})"


def _coerce_numeric(frame: pd.DataFrame) -> pd.DataFrame:
    """Turn numeric-looking columns into numbers, but keep codes such as
    FIPS ('01001') as text so leading zeros survive."""
    for column in frame.columns:
        series = frame[column]
        non_null = series.dropna()
        if non_null.empty:
            continue
        if non_null.map(lambda v: isinstance(v, (Decimal, int, float)) and not isinstance(v, bool)).all():
            frame[column] = pd.to_numeric(series.map(lambda v: float(v) if isinstance(v, Decimal) else v))
            continue
        if non_null.map(lambda v: isinstance(v, str)).all():
            text = non_null.astype(str)
            if text.str.fullmatch(_NUMERIC_TEXT).all() and not text.str.match(_LEADING_ZERO).any():
                frame[column] = pd.to_numeric(series)
            elif text.isin(["t", "f"]).all():
                frame[column] = series.map({"t": True, "f": False})
    return frame


class Database:
    """Minimal database wrapper: execute scripts, run queries, bulk-load rows."""

    def __init__(self, backend: str | None = None):
        backend = (backend or os.getenv("DB_BACKEND", "auto")).lower()
        if backend == "auto":
            backend = self._detect_backend()
        self.backend = backend
        self._conn = None
        if backend == "psycopg":
            import psycopg

            self._conn = psycopg.connect(**_connection_kwargs())
        elif backend == "psycopg2":
            import psycopg2

            self._conn = psycopg2.connect(**_connection_kwargs())
        elif backend == "psql":
            if shutil.which("psql") is None:
                raise RuntimeError("DB_BACKEND=psql but the psql client is not on PATH.")
        else:
            raise ValueError(f"Unknown DB_BACKEND '{backend}'. Use psycopg, psycopg2, psql or auto.")

    @staticmethod
    def _detect_backend() -> str:
        for module in ("psycopg", "psycopg2"):
            try:
                __import__(module)
                return module
            except ImportError:
                continue
        if shutil.which("psql"):
            return "psql"
        raise RuntimeError(
            "No PostgreSQL client found. Run `pip install -r requirements.txt` "
            "(installs psycopg) or install the psql command-line client."
        )

    # ------------------------------------------------------------------ psql
    def _psql(self, args: Sequence[str], stdin: str | None = None) -> str:
        env = os.environ.copy()
        k = _connection_kwargs()
        env.update({
            "PGHOST": k["host"], "PGPORT": str(k["port"]), "PGDATABASE": k["dbname"],
            "PGUSER": k["user"], "PGSSLMODE": k["sslmode"],
            "PGCONNECT_TIMEOUT": str(k["connect_timeout"]),
        })
        result = subprocess.run(
            ["psql", "-X", "-q", "-v", "ON_ERROR_STOP=1", *args],
            input=stdin, text=True, capture_output=True, env=env,
        )
        if result.returncode != 0:
            raise RuntimeError(result.stderr.strip() or "psql failed")
        return result.stdout

    # ---------------------------------------------------------------- public
    def execute(self, sql: str) -> None:
        """Run one SQL script (may contain many statements) in one transaction."""
        if self.backend == "psql":
            self._psql(["-1", "-f", "-"], stdin=sql)
            return
        try:
            with self._conn.cursor() as cur:
                cur.execute(sql)
            self._conn.commit()
        except Exception:
            self._conn.rollback()
            raise

    def execute_file(self, path) -> None:
        with open(path, encoding="utf-8") as handle:
            self.execute(handle.read())

    def query(self, sql: str) -> pd.DataFrame:
        """Run a SELECT and return the result as a DataFrame."""
        if self.backend == "psql":
            out = self._psql(["--csv", "-c", sql])
            if not out.strip():
                return pd.DataFrame()
            frame = pd.read_csv(io.StringIO(out), dtype=str, keep_default_na=False, na_values=[""])
            frame = frame.astype(object).where(frame.notna(), None)
            return _coerce_numeric(frame)
        try:
            with self._conn.cursor() as cur:
                cur.execute(sql)
                columns = [getattr(d, "name", None) or d[0] for d in cur.description]
                rows = cur.fetchall()
            self._conn.commit()
        except Exception:
            self._conn.rollback()
            raise
        return _coerce_numeric(pd.DataFrame(rows, columns=columns))

    def scalar(self, sql: str):
        frame = self.query(sql)
        return None if frame.empty else frame.iat[0, 0]

    def copy_rows(self, table: str, columns: Sequence[str], rows: Iterable[Sequence]) -> int:
        """Bulk-load rows with PostgreSQL COPY (CSV format). None becomes NULL."""
        buffer = io.StringIO()
        writer = csv.writer(buffer, lineterminator="\n")
        count = 0
        for row in rows:
            writer.writerow(["" if v is None else v for v in row])
            count += 1
        column_list = ", ".join('"' + c.replace('"', '""') + '"' for c in columns)
        copy_sql = f"COPY {table} ({column_list}) FROM STDIN WITH (FORMAT csv)"
        data = buffer.getvalue()
        if self.backend == "psql":
            with tempfile.NamedTemporaryFile("w", suffix=".csv", delete=False, encoding="utf-8") as tmp:
                tmp.write(data)
                tmp_path = tmp.name
            try:
                self._psql(["-c", f"\\copy {table} ({column_list}) FROM '{tmp_path}' WITH (FORMAT csv)"])
            finally:
                os.unlink(tmp_path)
            return count
        try:
            with self._conn.cursor() as cur:
                if self.backend == "psycopg":
                    with cur.copy(copy_sql) as copy:
                        copy.write(data)
                else:
                    cur.copy_expert(copy_sql, io.StringIO(data))
            self._conn.commit()
        except Exception:
            self._conn.rollback()
            raise
        return count

    def close(self) -> None:
        if self._conn is not None:
            self._conn.close()
            self._conn = None

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()
