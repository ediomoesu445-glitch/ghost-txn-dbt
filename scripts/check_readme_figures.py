"""Check that every figure in the README's Findings matches the committed analyses.

Run from the project root, after `dbt build` (it needs the real data):
    .venv\\Scripts\\python.exe scripts\\check_readme_figures.py

It compiles the four analyses in analyses/, runs them against ghost_txn.duckdb,
formats each result the way the README prints it (1,281,545 / 82.7% / 20x),
and checks that value appears on the README line it belongs to. Any stale
figure is listed and the script exits with code 1.

Scope: README.md only. findings.md and STUDY.md repeat many of these figures
but are not checked. Needs the data, so it runs locally, not in CI.
"""

import re
import shutil
import subprocess
import sys
from pathlib import Path

import duckdb

ROOT = Path(__file__).resolve().parent.parent
COMPILED = ROOT / "target" / "compiled" / "ghost_txn" / "analyses"
README = ROOT / "README.md"
DB = ROOT / "ghost_txn.duckdb"


# --- formatting, matching how the README prints numbers ----------------------

def count(v):            # 1281545 -> "1,281,545"
    return f"{int(v):,}"

def pct(decimals):       # pct(1)(82.71) -> "82.7%"
    return lambda v: f"{float(v):.{decimals}f}%"

def pct_whole_if_round(v):   # 100.0 -> "100%", 8.8 -> "8.8%"
    v = float(v)
    return f"{v:.0f}%" if v == int(v) else f"{v:.1f}%"

def lift(v):             # 811.1 -> "811x", 4.87 -> "4.9x"
    v = float(v)
    return f"{v:.0f}×" if v >= 10 else f"{v:.1f}×"


# --- run the analyses --------------------------------------------------------

def compile_analyses() -> None:
    dbt = Path(sys.executable).with_name("dbt.exe" if sys.platform == "win32" else "dbt")
    dbt_cmd = str(dbt) if dbt.exists() else shutil.which("dbt")
    if not dbt_cmd:
        raise SystemExit("dbt not found: run this with the project's .venv Python")
    subprocess.run([dbt_cmd, "compile", "--select", "resource_type:analysis", "--quiet"],
                   cwd=ROOT, check=True)


def run_analysis(con, name: str) -> list[dict]:
    cur = con.execute((COMPILED / f"{name}.sql").read_text(encoding="utf-8"))
    cols = [d[0] for d in cur.description]
    return [dict(zip(cols, row)) for row in cur.fetchall()]


def row(rows: list[dict], **match) -> dict:
    """The one row whose columns start with the given values."""
    found = [r for r in rows if all(str(r[k]).startswith(str(v)) for k, v in match.items())]
    if len(found) != 1:
        raise SystemExit(f"expected exactly one row matching {match}, found {len(found)}")
    return found[0]


# --- the checks --------------------------------------------------------------

def share(part, whole) -> float:
    """part / whole as a percentage, from the raw counts.

    Always compute from counts, never from the queries' rounded *_pct columns:
    re-rounding an already-rounded value gives wrong answers (0.6253% is
    printed by the query as 0.625, which would then round to 0.62)."""
    return 100.0 * float(part) / float(whole)


def build_checks(con) -> list[tuple[str, str, str]]:
    """(description, expected text, README line context) for every figure."""
    fc = run_analysis(con, "flag_count_precision")
    fb = run_analysis(con, "flag_breakdown")
    rq = run_analysis(con, "review_queue_performance")
    th = run_analysis(con, "temporal_holdout")
    fraud_total = row(fb, measure="base rate")["fraud_caught"]   # 8,213
    checks = []

    # Findings 1: flag_count thresholds table (lines start "| 4 |", "| **2** |" ...)
    for k, ctx in [(4, "| 4 |"), (3, "| 3 |"), (2, "| **2** |"), (1, "| 1 |")]:
        r = row(fc, flag_count=k)
        flagged, caught = r["flagged_if_threshold"], r["fraud_caught_if_threshold"]
        checks += [
            (f"flag_count >= {k}: flagged",   count(flagged),                                 ctx),
            (f"flag_count >= {k}: precision", pct(2)(share(caught, flagged)),                ctx),
            (f"flag_count >= {k}: recall",    pct_whole_if_round(round(share(caught, fraud_total), 1)), ctx),
        ]
    r = row(fb, measure="flag_high_velocity")
    checks.append(("velocity flag precision", pct(3)(share(r["fraud_caught"], r["flagged"])),
                   "velocity flag is below"))

    # Findings 2: review queue priority table and comparisons
    for p, ctx in [(1, "| 1 | both rules"), (2, "| 2 | sender drained"),
                   (3, "| 3 | funds didn't land"), (4, "| 4 | funds didn't land")]:
        r = row(rq, measure=f"priority {p}")
        checks += [
            (f"priority {p}: rows",      count(r["flagged"]),                               ctx),
            (f"priority {p}: precision", pct(0)(share(r["fraud_caught"], r["flagged"])),   ctx),
        ]
    r = row(rq, measure="whole queue")
    checks += [
        ("whole queue: rows",      count(r["flagged"]),                              "**All**"),
        ("whole queue: precision", pct(1)(share(r["fraud_caught"], r["flagged"])),  "**All**"),
        ("whole queue: recall",    pct(1)(share(r["fraud_caught"], fraud_total)),   "**All**"),
    ]
    r = row(rq, measure="without exact-drain")
    ctx = 'only the "funds did not land'
    checks += [
        ("without drain: rows",         count(r["flagged"]),                             ctx),
        ("without drain: fraud caught", count(r["fraud_caught"]),                        ctx),
        ("without drain: recall",       pct(1)(share(r["fraud_caught"], fraud_total)),  ctx),
        ("without drain: precision",    pct(1)(share(r["fraud_caught"], r["flagged"])), ctx),
    ]
    r = row(rq, measure="simulator")
    checks += [
        ("simulator rule: fraud caught", f"catches {count(r['fraud_caught'])} of {count(fraud_total)}",
         "isFlaggedFraud"),
        ("simulator rule: recall",       pct(1)(share(r["fraud_caught"], fraud_total)), "isFlaggedFraud"),
    ]

    # Findings 3: temporal hold-out
    base = {s: row(th, approach="base rate", split=s) for s in ("train", "test")}
    base_rate = {s: share(base[s]["fraud_total"], base[s]["flagged"]) for s in base}
    checks += [
        ("hold-out: train transactions", count(base["train"]["flagged"]),      "train holds"),
        ("hold-out: train base rate",    pct(3)(base_rate["train"]),           "train holds"),
        ("hold-out: test transactions",  count(base["test"]["flagged"]),       "train holds"),
        ("hold-out: test base rate",     pct(3)(base_rate["test"]),            "train holds"),
    ]

    chosen_label = row(th, approach="flag count: chosen", split="train")["approach"]
    # "10x spike, >20 in 24h, >=3 flags"  ->  "10× spike, > 20 in 24h, ≥ 3 flags"
    readme_style = chosen_label.split("(", 1)[1].rstrip(")").replace("x spike", "× spike")
    readme_style = re.sub(r">=(\d)", r"≥ \1", readme_style)
    readme_style = re.sub(r">(\d)", r"> \1", readme_style)
    checks.append(("hold-out: chosen thresholds", readme_style, "tuned on train"))

    # precision / recall / lift on each split, in the README's rounding
    holdout_rows = [
        ("flag count: chosen",  "tuned on train",            {"train": pct(2), "test": pct(1)}),
        ("flag count: current", "original defaults",          {"train": pct(2), "test": pct(1)}),
        ("review queue: both",  "Review queue, both rules",   {"train": pct(1), "test": pct(0)}),
        ("review queue: without", "Review queue, without",    {"train": pct(1), "test": pct(0)}),
    ]
    for approach, ctx, prec_fmt in holdout_rows:
        for split in ("train", "test"):
            r = row(th, approach=approach, split=split)
            p = share(r["fraud_caught"], r["flagged"])
            rec = share(r["fraud_caught"], r["fraud_total"])
            checks += [
                (f"hold-out {approach} ({split}): precision", prec_fmt[split](p),         ctx),
                (f"hold-out {approach} ({split}): recall",    pct(1)(rec),                ctx),
                (f"hold-out {approach} ({split}): lift",      lift(p / base_rate[split]), ctx),
            ]
    r = row(th, approach="review queue: without", split="train")
    checks.append(("limitations: honest estimate",
                   f"{pct(1)(share(r['fraud_caught'], r['fraud_total']))} recall at "
                   f"{pct(1)(share(r['fraud_caught'], r['flagged']))} precision",
                   "On the training hours alone"))
    return checks


def main() -> None:
    if "--no-compile" not in sys.argv:
        compile_analyses()
    con = duckdb.connect(str(DB), read_only=True)
    checks = build_checks(con)
    lines = README.read_text(encoding="utf-8").splitlines()

    failures = 0
    for description, expected, context in checks:
        ok = any(context in line and expected in line for line in lines)
        failures += not ok
        print(f"{'ok  ' if ok else 'FAIL'}  {description:45} {expected!r}")
        if not ok:
            near = [l.strip()[:110] for l in lines if context in l]
            print(f"        expected on a line containing {context!r}; found: {near or 'no such line'}")
    print(f"\n{len(checks) - failures} of {len(checks)} README figures match the analyses.")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
