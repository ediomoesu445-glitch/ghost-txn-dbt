{% docs __overview__ %}
# ghost_txn

Flags suspicious mobile-money transactions for human review. Built with dbt on
DuckDB from the PaySim synthetic dataset: 6,362,620 transactions, of which
8,213 (0.129%) are fraud.

## The pipeline

| Layer | Model | Built as | What it does |
|---|---|---|---|
| Source | `paysim.raw_transactions` | table (loaded by `scripts/load_raw.py`) | The CSV as delivered, with explicit types |
| Staging | `stg_transactions` | view | Renames to snake_case, casts types, turns 0/1 labels into booleans, adds `transaction_id` |
| Intermediate | `int_account_activity` | table | Per **receiving** account: `txn_sequence`, `txns_last_24h`, `avg_prior_amount` |
| Mart | `mart_review_queue` | table | The review queue: 9,872 flagged transactions with a priority (1–4) and a plain-language reason |
| Mart | `fct_flagged_transactions` | table | Every transaction with four boolean flags and `flag_count`, for measuring precision and recall |

Open the lineage graph with the blue button at the bottom right. Green is the
raw source; everything else is built by dbt from `source()` and `ref()` calls.

## Where to start

- **Reviewers:** `mart_review_queue`. Work through it by `review_priority`, then `amount` descending.
- **How the rules perform:** `findings.md` in the repository. Counting flags never gets
  above 1.1% precision; the two specific rules in the review queue catch 99.4% of
  fraud at 82.7% precision.
- **Does it hold over time?** `analyses/temporal_holdout.sql` tunes thresholds on the first
  70% of hours and scores the last 30%. The queue's recall holds (99.4% → 99.6%); flag
  counting still fails.
- **Before trusting any number:** PaySim is synthetic, and the best rule matches how the
  simulator generates fraud. Expect much weaker results on real data. The README's
  Limitations section explains why.

## Conventions

- Features describe the **receiving** account: PaySim senders almost never transact twice.
- `is_fraud` is used only to evaluate rules, never as an input to them.
- `is_fraud` stops at `int_account_activity`: neither mart contains it, and a test enforces that.
- 47 data tests run with `dbt build`; a warn-level test checks the review queue keeps ≥ 95% recall.
- 5 unit tests check the cleaning, rule and window logic against hand-made rows; GitHub Actions runs them,
  plus a zero-row build of every model, on every push.
{% enddocs %}
