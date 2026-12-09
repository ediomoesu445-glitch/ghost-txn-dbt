# Findings: how well does counting risk flags find fraud?

Model: `fct_flagged_transactions` (all 6,362,620 PaySim transactions, four boolean flags, `flag_count` 0–4).
Query: `analyses/flag_count_precision.sql`. Fraud label `is_fraud` is used only to evaluate, never as a flag input.

**Base rate:** 8,213 fraud in 6,362,620 transactions = **0.129%**. Flagging at random gives 0.129% precision. Every number below should be compared with that.

## The four flags

| Flag | Definition | Flagged | Fraud | Precision | Recall |
|---|---|---|---|---|---|
| `flag_risky_type` | TRANSFER or CASH_OUT | 2,770,409 | 8,213 | 0.296% | 100.0% |
| `flag_origin_drained` | sender balance > 0 before, = 0 after | 1,520,581 | 8,012 | 0.527% | 97.6% |
| `flag_amount_spike` | amount > 5× recipient's avg of prior ≤20 receipts (needs 3+) | 88,001 | 696 | 0.791% | 8.5% |
| `flag_high_velocity` | > 10 other receipts to recipient in 24h | 114,316 | 35 | **0.031%** | 0.4% |

"Account" means the receiving account: PaySim senders almost never transact twice, so sender history is empty.

## Precision and recall by flag_count

| flag_count | Txns at this level | Fraud | Precision at this level | Flagged if threshold is ≥ this | Fraud caught | Precision at threshold | **Recall at threshold** | Reviews per fraud caught |
|---|---|---|---|---|---|---|---|---|
| 4 | 993 | 11 | 1.108% | 993 | 11 | 1.108% | **0.1%** | 90 |
| 3 | 65,240 | 708 | 1.085% | 66,233 | 719 | 1.086% | **8.8%** | 92 |
| 2 | 1,215,312 | 7,294 | 0.600% | 1,281,545 | 8,013 | 0.625% | **97.6%** | 160 |
| 1 | 1,862,991 | 200 | 0.011% | 3,144,536 | 8,213 | 0.261% | **100.0%** | 383 |
| 0 | 3,218,084 | 0 | 0.000% | 6,362,620 | 8,213 | 0.129% | 100.0% | 775 |

## At what threshold does precision become usable?

**At none of them.** The best precision any threshold reaches is 1.1%, meaning 99 of every 100 reviewed transactions are legitimate. A review queue is usually considered workable when at least 1 in 10 flags is real; this score never gets within a factor of 9 of that.

The only threshold worth discussing is **flag_count ≥ 2**: it catches 97.6% of fraud, but at 0.625% precision across 1,281,545 transactions (160 reviews per fraud found). That's 4.8× better than random, and still unworkable.

## What recall do I give up?

Moving from **≥ 2 to ≥ 3** cuts the queue from 1,281,545 to 66,233 transactions (−95%), but **recall falls from 97.6% to 8.8%: 7,294 fraud cases go unreviewed** in exchange for precision rising only from 0.625% to 1.086%. That is a terrible trade: you give up nearly 90 points of recall for under half a point of precision.

## Why the trade-off is so bad in this data

The cliff between 2 and 3 isn't a smooth precision/recall curve. It comes from how PaySim fraud looks:

1. **Almost all fraud carries exactly the same two flags.** 7,293 of 8,213 fraud cases are `risky_type` + `origin_drained` and nothing else. Fraud in PaySim is "take over an account, transfer or cash out the entire balance". That is two flags.
2. **The other two flags describe the recipient, and fraud recipients are new and quiet.** In `int_account_activity`, 86% of fraud went to a recipient with no other receipts in 24h. So:
   - `flag_amount_spike` structurally cannot fire on most fraud: it needs 3+ prior receipts to define "normal", and most fraud recipients have none.
   - `flag_high_velocity` is an **anti-signal**: 0.031% precision, *below* the 0.129% base rate. A busy recipient is 4× *less* likely to be fraud. Adding it to a 2-flag fraud case pushes precision down (the velocity + drained + risky combination is 0.11%).
3. **The flags aren't equally strong, but `flag_count` adds them as if they were.** `risky_type` is a scope filter (100% recall, 0.30% precision), not evidence. Literal "drained to zero" also catches ordinary customers who send more than they hold and end at 0. Counting gives these the same weight as genuinely rare events, so a high count mostly means "TRANSFER/CASH_OUT that left a zero balance", which describes 1.19M transactions, not 8,000.
4. **Only 200 fraud cases have a single flag** (risky type, not drained). These are large frauds split into 10,000,000 chunks, PaySim's per-transaction cap, so the sender isn't emptied by any one chunk.

## What works instead: one precise rule beats a count of vague ones

Tightening "drained to zero" from *balance after = 0* to *amount = balance exactly* (sender sends their whole balance, to the cent):

| Rule (TRANSFER/CASH_OUT only) | Flagged | Fraud | Precision | Recall |
|---|---|---|---|---|
| balance after = 0 (spec, used in `flag_count`) | 1,188,074 | 8,012 | 0.67% | 97.6% |
| amount = balance before (exact drain) | **8,018** | **8,018** | **100%** | **97.6%** |

Same recall, 148× smaller queue. This is the rule behind `mart_review_queue` (99.4% recall at 82.7% precision when combined with a "funds didn't land in the recipient balance" rule).

**Caveat:** 100% precision isn't realistic. PaySim *generates* fraud by emptying the account, so the exact-drain rule is effectively reading how the simulator works. On real data, expect far lower numbers. The transferable lesson is about method: specific rules that fit how the fraud works beat counting generic red flags, and every flag should be measured on its own against the base rate before it goes into a score.

## Does it hold on unseen hours? (temporal hold-out)

`analyses/temporal_holdout.sql` chooses the flag-count thresholds on the earlier 70% of hours (steps 1–520, train) and scores them on the later 30% (steps 521–743, test). It searches 48 combinations (spike multiplier 2/3/5/10×, velocity cutoff 5/10/20, flag_count cutoff 1–4) and picks the best F1 on train.

The split is lopsided: train has 6,082,007 transactions at a 0.095% fraud rate, test has 280,613 at 0.867%, because legitimate volume collapses in PaySim's later hours while fraud continues. Precision therefore rises on test for every approach; recall and lift (precision ÷ base rate) are the fair comparisons.

| Approach | Train precision / recall / lift | Test precision / recall / lift |
|---|---|---|
| Flag count, tuned on train (10× spike, > 20 in 24h, ≥ 3 flags) | 1.91% / 5.8% / 20× | 16.6% / 4.7% / 19× |
| Flag count, original defaults (5×, > 10, ≥ 2) | 0.46% / 97.8% / 4.9× | 4.0% / 97.0% / 4.6× |
| Review queue, both rules | 77.1% / 99.4% / 811× | 100% / 99.6% / 115× |
| Review queue, without the exact-drain rule | 62.6% / 49.4% / 658× | 100% / 50.0% / 115× |

- Tuning the thresholds doesn't rescue flag counting: the best combination catches 5.8% of fraud on train and 4.7% on test.
- The review queue's recall is stable across time. Its 100% test precision reflects the near-absence of legitimate late-hour transactions, not better rules, and its rules were found by looking at all hours, so this is a stability check rather than a clean test.

## Interview summary

> Fraud is 0.129% of 6.36M PaySim transactions. I built four boolean flags and summed them. At flag_count ≥ 2 I catch 97.6% of fraud, but precision is only 0.63%: 160 reviews per fraud case. Raising the threshold to ≥ 3 only lifts precision to 1.09% while recall collapses to 8.8%, so I'd give up about 7,300 fraud cases to shrink the queue. No threshold is usable. The reason is structural: almost every fraud case has exactly the same two flags, and the other two flags describe busy, established recipients, while fraud goes to new, quiet ones; one of them is actually below the base rate. Replacing the flag count with a single precise rule, "the sender sends exactly their whole balance", gets 97.6% recall at 100% precision, though that's partly PaySim's simulation logic, so I'd expect much lower on real data.

## DuckDB-specific syntax used, and the BigQuery equivalent

| Where | DuckDB | BigQuery |
|---|---|---|
| `analyses/flag_count_precision.sql` | `count(*) filter (where is_fraud)` | `countif(is_fraud)` |
| `fct_flagged_transactions.sql` | `amount / nullif(avg_prior_amount, 0)` (standard SQL; runs on both) | `safe_divide(amount, avg_prior_amount)` |
| `fct_flagged_transactions.sql` | `cast(flag as integer)` via `dbt.type_int()` | renders as `cast(flag as int64)` automatically |

## Reproduce

```powershell
.\.venv\Scripts\dbt.exe deps
.\.venv\Scripts\dbt.exe build
.\.venv\Scripts\dbt.exe compile --select flag_count_precision flag_breakdown review_queue_performance temporal_holdout
# then run each file in target\compiled\ghost_txn\analyses\ against ghost_txn.duckdb
```

Every figure in this document comes from one of those four committed queries.
