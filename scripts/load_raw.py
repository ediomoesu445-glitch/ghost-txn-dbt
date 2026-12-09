"""Load the PaySim CSV into DuckDB as raw.raw_transactions.

This is the "EL" step that happens before dbt: dbt only transforms data that
is already in the warehouse, it doesn't load files.

Usage (from the project root):
    .venv\\Scripts\\python.exe scripts\\load_raw.py "C:\\path\\to\\paysim.csv"
    .venv\\Scripts\\python.exe scripts\\load_raw.py --schema-only

--schema-only creates the table with the right columns and zero rows. CI uses it
(there is no PaySim data on GitHub) so `dbt build --empty` has a source to read.

DUCKDB-SPECIFIC: read_csv() and the .duckdb file. On BigQuery you would do this
step with `bq load` (or LOAD DATA) into a `raw` dataset instead, with the same
column types (DECIMAL(18,2) -> NUMERIC, BIGINT -> INT64, VARCHAR -> STRING).
"""

import argparse
import time

import duckdb

# Column names exactly as in the CSV header; types chosen explicitly rather
# than inferred, so the raw table is the same on every machine.
COLUMNS = {
    "step": "INTEGER",           # hour of the simulation (1 step = 1 hour)
    "type": "VARCHAR",           # PAYMENT, TRANSFER, CASH_OUT, CASH_IN, DEBIT
    "amount": "DECIMAL(18,2)",
    "nameOrig": "VARCHAR",       # sending account
    "oldbalanceOrg": "DECIMAL(18,2)",
    "newbalanceOrig": "DECIMAL(18,2)",
    "nameDest": "VARCHAR",       # receiving account
    "oldbalanceDest": "DECIMAL(18,2)",
    "newbalanceDest": "DECIMAL(18,2)",
    "isFraud": "INTEGER",        # 0/1 label from the simulator
    "isFlaggedFraud": "INTEGER", # 0/1 flag from the simulator's own rule
}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("csv_path", nargs="?", help="path to paysim.csv")
    parser.add_argument("--db", default="ghost_txn.duckdb", help="DuckDB file")
    parser.add_argument("--schema-only", action="store_true",
                        help="create the empty table (no CSV needed), e.g. for CI")
    args = parser.parse_args()
    if not args.schema_only and not args.csv_path:
        parser.error("give the path to paysim.csv, or use --schema-only")

    con = duckdb.connect(args.db)
    started = time.time()
    con.execute("CREATE SCHEMA IF NOT EXISTS raw")

    if args.schema_only:
        # Same column names and types as a real load, zero rows.
        column_defs = ", ".join(f'"{k}" {v}' for k, v in COLUMNS.items())
        con.execute(f"CREATE OR REPLACE TABLE raw.raw_transactions ({column_defs})")
        print("Created empty raw.raw_transactions (schema only)")
        con.close()
        return

    # Build {'step': 'INTEGER', ...} as DuckDB struct literal text.
    columns_sql = "{" + ", ".join(f"'{k}': '{v}'" for k, v in COLUMNS.items()) + "}"
    csv_sql = args.csv_path.replace("'", "''")  # escape quotes in the path

    # CREATE OR REPLACE makes the script safe to re-run: it rebuilds the table.
    con.execute(
        "CREATE OR REPLACE TABLE raw.raw_transactions AS "
        f"SELECT * FROM read_csv('{csv_sql}', header = true, columns = {columns_sql})"
    )

    rows = con.execute("SELECT count(*) FROM raw.raw_transactions").fetchone()[0]
    print(f"Loaded raw.raw_transactions: {rows:,} rows in {time.time() - started:.1f}s")
    con.close()


if __name__ == "__main__":
    main()
