# STUDY.md: understanding and defending ghost_txn

This is your guide for maintaining and explaining the project on your own. Every number here was measured on this project's data. If you change a model, re-run `dbt build` and the analysis before quoting numbers again.

Contents:
1. [Every SQL file, explained](#1-every-sql-file-explained)
2. [15 likely interview questions, with model answers](#2-15-likely-interview-questions)
3. [5 concepts to learn properly, and what you'd struggle to defend](#3-five-concepts-you-should-understand-but-probably-dont-yet)
4. [What changes for real regulatory financial data](#4-what-changes-for-real-regulatory-financial-data)

---

## 1. Every SQL file, explained

**How to read dbt SQL.** Anything inside `{{ ... }}` or `{% ... %}` is **Jinja**, a templating language that dbt runs *before* the SQL reaches the database. `{{ ... }}` prints something into the SQL; `{% ... %}` is logic (loops, variables) that prints nothing. To see the plain SQL that actually ran, look in `target/compiled/ghost_txn/` after `dbt compile` or `dbt build`.

Every model follows the same shape: a chain of **CTEs** (`with name as (...)`), each doing one job, and a final `select * from <last CTE>`. dbt wraps that final select in `create view ... as` or `create table ... as` for you.

### 1.0 `scripts/load_raw.py` (the SQL inside it)

Not a dbt file, but it creates the table everything else reads.

```sql
CREATE SCHEMA IF NOT EXISTS raw
```
Make a schema (a folder for tables) called `raw`, unless it already exists. Raw data lives apart from what dbt builds (`main`).

```sql
CREATE OR REPLACE TABLE raw.raw_transactions AS
SELECT * FROM read_csv('<path>', header = true, columns = {'step': 'INTEGER', ...})
```
- `CREATE OR REPLACE TABLE ... AS SELECT`: build a table from a query, replacing any old version, so the script is safe to re-run.
- `read_csv(...)` is a **DuckDB-specific** function that reads a CSV file as if it were a table. On BigQuery you'd use `bq load` instead.
- `header = true`: the first line holds column names, not data.
- `columns = {...}` states each column's type explicitly instead of letting DuckDB guess. Money columns are `DECIMAL(18,2)`, an exact number with 2 decimal places.

### 1.1 `models/staging/stg_transactions.sql`

**Job:** one row per transaction, with clean names, explicit types, booleans instead of 0/1, and a generated ID. No business logic.

```sql
with
source as (
    select * from {{ source('paysim', 'raw_transactions') }}
),
```
- `with` starts the chain of CTEs.
- `source` is the first CTE's name. It just reads the raw table.
- `{{ source('paysim', 'raw_transactions') }}` is dbt's way of naming a table it didn't build. `models/sources.yml` says source `paysim` lives in schema `raw`, so this compiles to `"ghost_txn"."raw"."raw_transactions"`. It also tells dbt that this model depends on that table, which is what draws the first arrow in the lineage graph.

```sql
renamed as (
    select
        cast(step as {{ dbt.type_int() }})                 as step,
```
- `renamed` is the second CTE, where all the cleaning happens.
- `cast(x as type)` converts a value to a type. `{{ dbt.type_int() }}` prints the right integer type name for the warehouse: `integer` on DuckDB, `int64` on BigQuery.
- `as step` names the output column. `step` is the simulation hour, from 1 to 743.

```sql
        upper(trim(cast(type as {{ dbt.type_string() }}))) as transaction_type,
```
Read it inside-out: turn `type` into text, `trim` spaces off both ends, then `upper`-case it. That way `' transfer'` and `'TRANSFER'` can't count as different types. It's renamed `transaction_type` because `type` is a reserved word in several SQL dialects.

```sql
        cast(amount as {{ dbt.type_numeric() }})           as amount,
```
Convert the amount to an **exact** decimal: `numeric(28,6)` on DuckDB, `NUMERIC` on BigQuery. Floats can't store most decimal values exactly, so float sums drift and float equality checks fail. The mart compares `amount = origin_balance_before` exactly, which only works on exact decimals.

```sql
        trim(cast(nameOrig as {{ dbt.type_string() }}))    as origin_account_id,
        cast(oldbalanceOrg as {{ dbt.type_numeric() }})    as origin_balance_before,
        cast(newbalanceOrig as {{ dbt.type_numeric() }})   as origin_balance_after,
```
The sender's account ID, as trimmed text, and the sender's balance before and after, as exact decimals. Names change from PaySim's `nameOrig`/`oldbalanceOrg` to clearer snake_case.

```sql
        trim(cast(nameDest as {{ dbt.type_string() }}))    as dest_account_id,
        cast(oldbalanceDest as {{ dbt.type_numeric() }})   as dest_balance_before,
        cast(newbalanceDest as {{ dbt.type_numeric() }})   as dest_balance_after,
```
The same three for the recipient. IDs starting with `M` are merchants, whose balances are always 0 because PaySim doesn't record them.

```sql
        case cast(isFraud as {{ dbt.type_int() }})
            when 1 then true
            when 0 then false
        end                                                as is_fraud,
```
- `case x when 1 then true when 0 then false end` maps 1 to true and 0 to false.
- **Any other value, such as 2 or -1, matches neither branch, so the result is `NULL`.** That's deliberate: a `not_null` test on `is_fraud` then fails loudly. A plain `cast(isFraud as boolean)` would silently turn 2 into `true`.

```sql
        case cast(isFlaggedFraud as {{ dbt.type_int() }}) ... end as is_flagged_fraud
    from source
),
```
The same treatment for the simulator's own flag. `from source` reads from the first CTE.

```sql
with_id as (
    select
        {{ dbt_utils.generate_surrogate_key([
            'step', 'transaction_type', 'amount',
            'origin_account_id', 'origin_balance_before', 'origin_balance_after',
            'dest_account_id', 'dest_balance_before', 'dest_balance_after'
        ]) }} as transaction_id,
        renamed.*
    from renamed
)
select * from with_id
```
- `dbt_utils.generate_surrogate_key([...])` is a macro from the **dbt_utils** package, listed in `packages.yml` and installed with `dbt deps`. You give it a list of column names, and it prints SQL that:
  1. casts each column to text,
  2. replaces any NULL with the placeholder `'_dbt_utils_surrogate_key_null_'` (so a NULL can't silently collapse two different rows into one key),
  3. joins them with `'-'` separators (so values `1` then `23` and `12` then `3` can't both become `"123"`),
  4. takes the MD5 hash: a 32-character ID that's the same on every run.
- **The 9 columns are the transaction's own attributes.** The labels `is_fraud` and `is_flagged_fraud` are deliberately left out: a key should describe the transaction, not the answer we're trying to predict. These 9 are unique together, and the test in §1.6 enforces that.
- On DuckDB this compiles to `md5(cast(coalesce(cast(step as TEXT), '_dbt_utils_surrogate_key_null_') || '-' || ... as TEXT))`. Run `dbt compile` and open `target/compiled/.../stg_transactions.sql` to see it in full.
- `renamed.*` brings along every column from `renamed`.
- The last line returns the result. dbt wraps it in `create view main.stg_transactions as (...)`, because `dbt_project.yml` sets staging models to be views.

### 1.2 `models/intermediate/int_account_activity.sql`

**Job:** for each transaction, describe the **receiving** account's history at that moment.

```sql
with
transactions as (
    select * from {{ ref('stg_transactions') }}
),
```
`ref('stg_transactions')` points at another dbt model. It compiles to `"ghost_txn"."main"."stg_transactions"`, and it's how dbt knows to build staging first.

```sql
features as (
    select
        transactions.*,
```
Keep every staging column, then add three new ones.

```sql
        row_number() over (
            partition by dest_account_id
            order by step, transaction_id
        ) as txn_sequence,
```
- `over (...)` makes this a **window function**: it computes a value for each row using other rows, without collapsing them the way `group by` does.
- `partition by dest_account_id` treats each recipient's transactions as a separate group.
- `order by step, transaction_id` sorts within the group: by hour, then by ID to break ties within an hour. 249,148 recipient-hours contain more than one transaction.
- `row_number()` numbers the rows 1, 2, 3, …, so 1 is the recipient's first receipt.

```sql
        count(*) over (
            partition by dest_account_id
            order by step
            range between 23 preceding and current row
        ) - 1 as txns_last_24h,
```
- `range between 23 preceding and current row` is a **RANGE frame**: it includes every row whose `step` is between this row's step − 23 and this row's step. That's 24 hourly buckets, including the current hour.
- RANGE includes all rows with the **same** `step` (called "peers"), including ones that may have happened later within the hour.
- `count(*)` counts the rows in that frame, and `- 1` removes the current transaction itself. So this is "*other* receipts in the last 24 hours". It's never NULL: an empty frame counts as 0.

```sql
        cast(
            avg(amount) over (
                partition by dest_account_id
                order by step, transaction_id
                rows between 20 preceding and 1 preceding
            ) as {{ dbt.type_numeric() }}
        ) as avg_prior_amount
    from transactions
)
select * from features
```
- `rows between 20 preceding and 1 preceding` is a **ROWS frame**: the 20 rows before this one in sort order, ending one row *before* the current one, however far back in time they are.
- `avg(amount)` averages them. On a recipient's first receipt the frame is empty, and `avg` of nothing is **NULL**.
- `cast(... as numeric)` is needed because DuckDB's `avg()` returns a float. This turns it back into an exact decimal.
- dbt builds this as a **table**, set in `dbt_project.yml`: window functions over 6.3M rows are expensive, so they're computed once and stored.

### 1.3 `models/marts/mart_review_queue.sql`

**Job:** the queue a human works through. It keeps only flagged transactions and gives each a priority, a reason, and context.

```sql
with
activity as (
    select * from {{ ref('int_account_activity') }}
),
```
Read the intermediate model.

```sql
flagged as (
    select
        activity.*,
        (
            transaction_type in ('TRANSFER', 'CASH_OUT')
            and origin_balance_before > 0
            and amount = origin_balance_before
        ) as flag_account_drained,
```
A condition in brackets evaluates to `true` or `false`, so it can be stored as a boolean column. **Drained** means:
- a TRANSFER or CASH_OUT,
- the sender had money (`> 0`),
- and the amount **exactly** equals that balance: they sent everything, to the cent.

```sql
        (
            transaction_type in ('TRANSFER', 'CASH_OUT')
            and amount > 0
            and dest_balance_before = 0
            and dest_balance_after = 0
        ) as flag_dest_balance_unchanged
    from activity
),
```
**Funds didn't land:** money was sent, but the recipient's balance was 0 both before and after.

```sql
review_queue as (
    select
        transaction_id,
        case
            when flag_account_drained and flag_dest_balance_unchanged then 1
            when flag_account_drained then 2
            when txn_sequence = 1 then 3
            else 4
        end as review_priority,
```
A searched `case` checks each `when` in order and takes the **first** one that's true:
- **1:** both rules fired.
- **2:** drained only.
- **3:** reaching this line means only the "funds didn't land" rule fired, and this is the recipient's first-ever receipt.
- **4:** funds didn't land, and the recipient has history.

```sql
        case
            when ... then 'Sender account drained; funds did not land in recipient balance'
            ...
        end as review_reason,
```
The same branches, but producing a sentence for the reviewer.

```sql
        flag_account_drained,
        flag_dest_balance_unchanged,
        step, transaction_type, amount, origin_account_id, ... dest_balance_after,
```
Carry the flags and the transaction's own details through to the queue.

```sql
        (txn_sequence = 1) as is_first_receipt,
        txn_sequence as recipient_txn_sequence,
        txns_last_24h as recipient_txns_last_24h,
        avg_prior_amount as recipient_avg_prior_amount,
```
Context for the reviewer, renamed with `recipient_` so it's clear whose history this describes.

```sql
        case
            when txn_sequence > 3
                then cast(amount / nullif(avg_prior_amount, 0) as {{ dbt.type_numeric() }})
        end as amount_vs_prior_avg,
```
- The ratio is only computed if the recipient has at least 3 prior receipts (`txn_sequence > 3`). An average of one or two values isn't a meaningful baseline. Otherwise the `case` has no `else`, so the result is NULL.
- `nullif(avg_prior_amount, 0)` returns NULL if the average is 0, so the division gives NULL instead of failing. BigQuery's `safe_divide(a, b)` does the same thing.

```sql
        is_flagged_fraud
    from flagged
    where flag_account_drained or flag_dest_balance_unchanged
)
select * from review_queue
```
- `is_flagged_fraud`, the simulator's own rule, is kept as a baseline. **`is_fraud` is deliberately left out:** reviewers must not see the answer. It's still available through `flagged`, because `activity.*` brings in every intermediate column, but the final `select` lists columns explicitly, so it never reaches the table. Evaluation queries join back to `int_account_activity` on `transaction_id` to get it (§1.9–1.13). The test in §1.14 enforces this.
- `where ... or ...` keeps only rows where at least one rule fired: 9,872 of 6.3M.

### 1.4 `models/marts/fct_flagged_transactions.sql`

**Job:** every transaction with four boolean flags and their count. It exists to test whether counting flags works (it doesn't).

```sql
with
activity as ( select * from {{ ref('int_account_activity') }} ),
with_ratio as (
    select
        activity.*,
        case
            when txn_sequence > 3
                then amount / nullif(avg_prior_amount, 0)
        end as amount_vs_prior_avg
    from activity
),
```
The same ratio as the review queue: NULL without 3+ prior receipts or with a zero average.

```sql
flagged as (
    select
        with_ratio.*,
        coalesce(amount_vs_prior_avg > 5, false) as flag_amount_spike,
```
- `amount_vs_prior_avg > 5` is true, false or **NULL** (when the ratio is NULL).
- `coalesce(x, false)` returns the first non-NULL value, so NULL becomes `false`. "Can't tell" counts as "not flagged". The reason: the flags are added up below, and `1 + NULL` is NULL, which would wipe out `flag_count` for 43% of rows.

```sql
        txns_last_24h > 10 as flag_high_velocity,
        (origin_balance_before > 0 and origin_balance_after = 0) as flag_origin_drained,
        transaction_type in ('TRANSFER', 'CASH_OUT') as flag_risky_type
    from with_ratio
),
```
The three other flags. Note that `flag_origin_drained` checks the balance **after** is 0, which is looser than the review queue's `amount = balance`. That looseness is why it flags 1.5M rows (1.19M of them TRANSFER/CASH_OUT).

```sql
final as (
    select
        transaction_id, step, ..., flag_risky_type,
        cast(flag_amount_spike   as {{ dbt.type_int() }})
      + cast(flag_high_velocity  as {{ dbt.type_int() }})
      + cast(flag_origin_drained as {{ dbt.type_int() }})
      + cast(flag_risky_type     as {{ dbt.type_int() }}) as flag_count,
        is_flagged_fraud
    from flagged
)
select * from final
```
As in the review queue, the final column list deliberately leaves out `is_fraud`.
Casting a boolean to an integer gives true → 1 and false → 0. Adding the four gives `flag_count`, from 0 to 4.

### 1.5 `tests/generic/non_negative.sql`

```sql
{% test non_negative(model, column_name) %}
select {{ column_name }}
from {{ model }}
where {{ column_name }} < 0
{% endtest %}
```
- `{% test name(model, column_name) %}` defines a **reusable test**. dbt fills in `model` and `column_name` wherever YAML says `- non_negative`.
- **Every dbt test is a query that returns the bad rows.** Zero rows means pass. Here, a bad row is a negative value.
- NULLs aren't caught, because `NULL < 0` is NULL, not true. `not_null` is a separate test.

### 1.6 `tests/assert_stg_transactions_no_duplicate_rows.sql`

```sql
select step, transaction_type, ..., dest_balance_after, count(*) as occurrences
from {{ ref('stg_transactions') }}
group by step, transaction_type, ..., dest_balance_after
having count(*) > 1
```
- `group by` the same 9 columns the key is built from (no fraud labels) collapses rows that share all 9 into one group.
- `having count(*) > 1` keeps only groups with more than one row, which are duplicates. (`having` filters *after* grouping; `where` filters before.)
- Zero rows returned means no two transactions share all 9 attributes, which is what makes the hash ID unique. The `unique` test on `transaction_id` then checks the hash itself.

### 1.7 `tests/assert_stg_transactions_account_prefixes.sql`

```sql
select *
from {{ ref('stg_transactions') }}
where origin_account_id not like 'C%'
   or (dest_account_id like 'M%') != (transaction_type = 'PAYMENT')
```
- `like 'C%'` means "starts with C"; `%` matches anything.
- Rule 1: every sender must be a customer (C).
- Rule 2: `(A) != (B)` on two booleans is true when they **disagree**. So it returns rows where the recipient is a merchant but the type isn't PAYMENT, or the reverse. In PaySim, merchants receive PAYMENTs and only PAYMENTs.

### 1.8 `tests/assert_int_account_activity_null_only_on_first_txn.sql`

```sql
select transaction_id, dest_account_id, txn_sequence, avg_prior_amount
from {{ ref('int_account_activity') }}
where (txn_sequence = 1) != (avg_prior_amount is null)
```
"`avg_prior_amount` is NULL" and "this is the first receipt" must be true together or false together. A row where they disagree means the window frame is wrong. `is null` always returns true or false, never NULL, so this comparison is safe.

### 1.9 `tests/assert_review_queue_recall.sql`

```sql
{{ config(severity = 'warn') }}
```
If this test fails, dbt prints a WARN and carries on, instead of failing the run.

```sql
with
all_fraud as (
    select count(*) as fraud_total from {{ ref('int_account_activity') }} where is_fraud
),
caught as (
    select count(*) as fraud_caught
    from {{ ref('mart_review_queue') }} as queue
    join {{ ref('int_account_activity') }} as activity
      on queue.transaction_id = activity.transaction_id
    where activity.is_fraud
)
```
- Count all fraud (8,213), and the fraud that's in the queue (8,166). `where is_fraud` works because `is_fraud` is already a boolean.
- **The queue doesn't carry the label,** so `caught` joins each queued transaction back to `int_account_activity` on `transaction_id` to look it up. `as queue` and `as activity` are short names (aliases) for the two tables, so `queue.transaction_id` says which table's column is meant. Every queued transaction exists in the intermediate model (the `relationships` test checks this), so the join neither gains nor loses rows.

```sql
select fraud_caught, fraud_total, 1.0 * fraud_caught / fraud_total as recall
from all_fraud
cross join caught
where 1.0 * fraud_caught / fraud_total < 0.95
```
- `cross join` pairs every row of one with every row of the other. Each has exactly one row, so the result is one row holding both counts.
- `1.0 *` forces decimal division. Integer divided by integer would round down to 0 in some databases.
- The test returns a row, and so warns, only if recall is below 95%.

### 1.10 `analyses/flag_count_precision.sql`

An **analysis**: dbt compiles it, with `ref()` working, but never builds it. You run the compiled SQL yourself.

```sql
with
by_level as (
    select flagged.flag_count, count(*) as txns,
           count(*) filter (where activity.is_fraud) as fraud
    from {{ ref('fct_flagged_transactions') }} as flagged
    join {{ ref('int_account_activity') }} as activity
      on flagged.transaction_id = activity.transaction_id
    group by flagged.flag_count
),
```
One row per `flag_count` (0–4), with the total transactions and how many are fraud. As in §1.9, the label comes from a join to `int_account_activity`, because the mart doesn't carry it. `count(*) filter (where ...)` counts only matching rows. That's **DuckDB/PostgreSQL syntax**; BigQuery's equivalent is `countif(is_fraud)`.

```sql
cumulative as (
    select flag_count, txns, fraud,
        sum(txns)  over (order by flag_count desc rows between unbounded preceding and current row) as txns_at_or_above,
        sum(fraud) over (order by flag_count desc rows between unbounded preceding and current row) as fraud_at_or_above,
        sum(fraud) over () as fraud_total
    from by_level
),
```
- `order by flag_count desc` with `unbounded preceding and current row` gives a **running total** from 4 downwards. The row for 2 holds the totals for 4 + 3 + 2, meaning "if I review everything with at least 2 flags".
- `sum(fraud) over ()` has an empty window, so it covers all rows: total fraud, repeated on every row.

```sql
select flag_count, txns, fraud,
    round(100.0 * fraud / txns, 3) as precision_pct,
    txns_at_or_above as flagged_if_threshold,
    fraud_at_or_above as fraud_caught_if_threshold,
    round(100.0 * fraud_at_or_above / txns_at_or_above, 3) as precision_at_threshold_pct,
    round(100.0 * fraud_at_or_above / fraud_total, 1) as recall_at_threshold_pct
from cumulative
order by flag_count desc
```
- **Precision** is fraud ÷ flagged: of what you review, how much is real.
- **Recall** is fraud caught ÷ all fraud: of all the fraud, how much you catch.
- `round(x, 3)` keeps 3 decimal places.

### 1.11 `analyses/flag_breakdown.sql`

**Job:** the per-flag numbers behind the explanations in `findings.md`, such as the velocity flag's 0.031% and the loose vs exact drain rule.

```sql
txns as (
    select flagged.*, activity.is_fraud
    from {{ ref('fct_flagged_transactions') }} as flagged
    join {{ ref('int_account_activity') }} as activity
      on flagged.transaction_id = activity.transaction_id
),
```
The first CTE takes every column of the mart (`flagged.*`) and adds the label from the intermediate model, because the mart doesn't carry it. Everything after this reads from `txns` as if the label had always been there. The other two analyses (§1.12, §1.13) start the same way.

```sql
measures as (
    select 'flag_amount_spike' as measure,
           sum(case when flag_amount_spike then 1 else 0 end) as flagged,
           sum(case when flag_amount_spike and is_fraud then 1 else 0 end) as fraud_caught
    from txns
    union all
    select 'flag_high_velocity', ...
```
- `sum(case when X then 1 else 0 end)` counts the rows where X is true. It's the portable version of DuckDB's `count(*) filter (where X)`, and it runs on BigQuery too.
- Each `select ... union all` adds one row: one measure, how many rows it flags, and how many of those are fraud. `union all` stacks the results without removing duplicates; plain `union` would, and would be slower.
- The measures cover: each flag alone; the loose drain (`balance after = 0`) vs the exact drain (`amount = balance before`); the two flag combinations quoted in `findings.md`; and fraud going to quiet recipients.

```sql
select measures.measure, measures.flagged, measures.fraud_caught,
    round(100.0 * measures.fraud_caught / nullif(measures.flagged, 0), 3) as precision_pct,
    round(100.0 * measures.fraud_caught / totals.fraud_total, 1)          as recall_pct
from measures
cross join totals
```
- `totals` is a one-row CTE holding all fraud (8,213). `cross join` attaches it to every measure, so recall can be computed on each row.

### 1.12 `analyses/review_queue_performance.sql`

**Job:** every review-queue number in the README: each priority, the whole queue, the queue without the drain rule, and the simulator's own rule.

- Same pattern as 1.11. The `queue` CTE joins the review queue to `int_account_activity` to get the label. The other CTEs each produce rows of `measure, flagged, fraud_caught`, stacked with `union all`, then precision and recall on top.
- `by_priority` uses `group by review_priority` to produce one row per priority. `'priority ' || cast(review_priority as text)` builds the label; `||` joins strings.
- `without_drain` keeps only rows where `flag_dest_balance_unchanged` is true. That's the queue you'd have if you dropped the exact-drain rule.
- `nullif(combined.flagged, 0)` guards against dividing by zero if a measure ever flags nothing.

### 1.13 `analyses/temporal_holdout.sql`

**Job:** choose thresholds on early hours, then check them on later hours the choice never saw.

```sql
case when step <= 520 then 'train' else 'test' end as split
```
Hours 1–520 (70% of 743) are **train**, and hours 521–743 are **test**. Note that this is 70% of *hours*, not of rows: train has 95.6% of all transactions.

```sql
spike_options as (select 2 as spike_x union all select 3 union all select 5 union all select 10),
velocity_options as (select 5 as velocity_min union all select 10 union all select 20),
flag_options as (select 1 as min_flags union all select 2 union all select 3 union all select 4),
grid as (select ... from spike_options cross join velocity_options cross join flag_options)
```
- Each `*_options` CTE is a tiny table of candidate values, built with `select ... union all`. That works on both DuckDB and BigQuery, unlike `VALUES` lists.
- `cross join` makes every combination: 4 × 3 × 4 = **48 threshold settings**.

```sql
scored as (
    select grid.spike_x, ..., txns.split, txns.is_fraud,
        (case when coalesce(txns.amount_vs_prior_avg > grid.spike_x, false) then 1 else 0 end
       + case when txns.txns_last_24h > grid.velocity_min then 1 else 0 end
       + case when txns.flag_origin_drained then 1 else 0 end
       + case when txns.flag_risky_type then 1 else 0 end) as flag_count
    from txns
    cross join grid
)
```
Every transaction is re-scored under every setting: 6.3M × 48 rows, which DuckDB handles in about 25 seconds. `flag_count` is rebuilt using that setting's thresholds instead of the fixed 5× and > 10.

```sql
chosen as (
    select spike_x, velocity_min, min_flags
    from (
        select ..., row_number() over (
                order by 2 * precision_rate * recall_rate
                             / nullif(precision_rate + recall_rate, 0) desc,
                         precision_rate desc) as rank_on_train
        from grid_metrics
        where split = 'train'
    ) ranked
    where rank_on_train = 1
)
```
- `where split = 'train'`: **the choice only ever looks at training hours.** This line is what makes it a hold-out.
- `2 × P × R / (P + R)` is **F1**, which balances precision and recall. A setting can't win by maximising just one of them.
- `row_number() over (order by F1 desc, precision desc)` ranks the 48 settings, and `rank_on_train = 1` keeps the best. Ties go to the higher precision.

The rest joins the chosen setting back to its **train and test** results, adds the original defaults and the review queue on both splits, and adds each split's base rate. **The base-rate rows matter:** test has a 9× higher fraud rate, so compare recall and lift (precision ÷ base rate), not raw precision.

### 1.14 `tests/assert_marts_exclude_fraud_label.sql`

**Job:** fail if `is_fraud` ever appears as a column in either mart.

```sql
-- depends_on: {{ ref('mart_review_queue') }}
-- depends_on: {{ ref('fct_flagged_transactions') }}
```
dbt learns what a file depends on by reading its `ref()` calls when it parses the project. The `ref()` calls further down sit inside `{% if execute %}`, which parsing skips, so without these two lines dbt stops with "unable to infer all dependencies". dbt reads `ref()` even inside a comment, so these lines declare the dependencies. They also make sure the test runs only after both marts are built.

```sql
{%- set marts_with_label = [] -%}
{%- if execute -%}
    {%- for mart in ['mart_review_queue', 'fct_flagged_transactions'] -%}
        {%- for column in adapter.get_columns_in_relation(ref(mart)) -%}
            {%- if column.name | lower == 'is_fraud' -%}
                {%- do marts_with_label.append(mart) -%}
            {%- endif -%}
        {%- endfor -%}
    {%- endfor -%}
{%- endif %}
```
- `set marts_with_label = []` starts an empty Jinja list.
- `if execute`: `execute` is true only when dbt is actually running against the warehouse, not while it's just parsing. The column lookup needs real tables, so it only happens then.
- `adapter.get_columns_in_relation(ref(mart))` asks the warehouse for the table's real columns. It's a dbt built-in that works on any adapter.
- `column.name | lower == 'is_fraud'`: `| lower` is a Jinja filter that lower-cases the name, so `IS_FRAUD` would be caught too. Any match adds that mart's name to the list.

```sql
{% if marts_with_label %}
select 'mart_review_queue' as mart_with_fraud_label  -- one line per offending mart
...
{% else %}
select cast(null as text) as mart_with_fraud_label where 1 = 0
{% endif %}
```
- If any mart has the label, the test returns one row per offending mart, which fails the test and names the culprit.
- Otherwise it returns `where 1 = 0`, a query that can never return a row, so it passes.

**How it was checked:** it was run against the old marts, which still had the label, and returned `FAIL 2`, naming both. After the marts were rebuilt it passed. A test you've never seen fail could be a test that can't fail.

### 1.15 Unit tests (the `unit_tests:` blocks in `models/intermediate/schema.yml` and `models/marts/schema.yml`)

Not a SQL file, but the most direct test of the SQL logic, so it belongs here.

```yaml
unit_tests:
  - name: priority_rules
    model: mart_review_queue
    given:
      - input: ref('int_account_activity')
        rows:
          - {transaction_id: 'p1', transaction_type: 'TRANSFER', amount: 500, origin_balance_before: 500, dest_balance_before: 0, dest_balance_after: 0, txn_sequence: 1}
          ...
    expect:
      rows:
        - {transaction_id: 'p1', review_priority: 1, flag_account_drained: true, flag_dest_balance_unchanged: true}
        ...
```
- `model:` is the model under test. `given:` replaces each of its inputs, here `ref('int_account_activity')`, with the rows you write. dbt swaps them in as a CTE, so the real 6.3M-row table is never read.
- **Columns you leave out are NULL.** Only the columns the logic needs are written, which keeps each row readable.
- `expect:` lists the output rows. **Only the columns you list are compared.** Any row that's missing or extra fails the test. That's how `priority_rules` proves the PAYMENT, the partial transfer and the zero-balance sender (`x1`–`x3`) are *excluded*: they're in `given` but not in `expect`.
- **Data tests vs unit tests:** a data test asks "is this real data valid?" (priority is 1–4). A unit test asks "does this logic do what I meant?" (*this* transaction gets priority 3). The project needs both.
- **When one fails** you get a diff: each `→` shows expected → actual for the rows that differ. When the 20-row average was deliberately broken to include the current row, the diff showed `NULL→100` on a recipient's first transaction.
- **Staging has one too, `cleaning_and_label_guard`.** Its input is `source('paysim', 'raw_transactions')` with the raw column names (`isFraud`, `nameOrig`). It feeds `' transfer '`, padded IDs, and labels of 1, 0 and **2**. When the guarded `case` was swapped for a plain `cast(isFraud as boolean)`, the test failed with `is_fraud: NULL→True` on the row with label 2: exactly the silent mislabel the `case` exists to prevent.

**Keeping the README honest: `scripts/check_readme_figures.py`.** Not a dbt test, a plain Python script. It compiles and runs the four analyses, formats each result the way the README prints it, and checks it appears on the README line it belongs to: 60 figures in all. Two details worth being able to explain:
- It computes every percentage and lift **from the raw counts**, never from the queries' rounded `_pct` columns. Rounding an already-rounded number gives wrong answers: the query prints 0.6253% as `0.625`, which then rounds to `0.62`, but the true two-decimal value is `0.63`.
- It needs the real data, so it runs locally after `dbt build`, not in CI. It checks the README only.

**CI (`.github/workflows/dbt-ci.yml`)** runs on every push to `main` and every pull request:
1. **Install** the pinned versions: `pip install -r requirements.txt` and `dbt deps`.
2. **`python scripts/load_raw.py --schema-only`** creates the source table with its columns and **zero rows**, because the PaySim data isn't on GitHub.
3. **`dbt build --empty`** builds every model with zero rows. That proves all SQL, Jinja and `ref()` calls compile and run; data tests pass trivially on empty tables, and the **unit tests run for real** because they bring their own rows.
4. **`dbt compile`** on the four analyses.

A green badge at the top of the README means the latest push passed. The limitation to say out loud: CI doesn't check the data itself. That still happens locally with `dbt build`.

---

## 2. 15 likely interview questions

Answers are in first person, using this project's real numbers. Rehearse them out loud, in your own words. Memorised answers sound memorised.

**Q1. Walk me through the project.**
> I built a dbt pipeline on DuckDB that turns 6.36 million synthetic mobile-money transactions (PaySim) into a review queue for fraud analysts. Raw data loads into a `raw` schema. A staging view cleans and types it and adds a surrogate key. An intermediate table computes window features per receiving account. Two marts sit on top: a reviewer queue of 9,872 transactions with priorities and reasons, and a scoring table I used to show that counting red flags doesn't work. The fraud label never reaches the marts; evaluation joins back for it. It has 47 data tests and hosted docs, and it's on GitHub.

**Q2. Why staging, intermediate and mart layers? Why views and tables?**
> Each layer has one job. Staging only renames and casts, so it's built as a cheap view that's always current. Intermediate does the expensive window functions over 6.3M rows, so it's a table: computed once, reused by both marts. Marts are tables because reviewers query them repeatedly. I measured the difference: the same `unique` test took 37.7 seconds against the staging view and 1.6 seconds against the intermediate table.

**Q3. What do `ref()` and `source()` do?**
> `source()` names a table dbt didn't build, my raw load. `ref()` names a dbt model. Both compile to the full table name for whichever warehouse I'm targeting, so the same code runs on DuckDB or BigQuery. More importantly, dbt reads them to build the dependency graph. That's how `dbt build` knows to build and test staging before intermediate, and to skip downstream models if an upstream test fails.

**Q4. PaySim has no transaction ID. How did you handle that?**
> First I checked that the 9 transaction attributes (step, type, amount, both account IDs and the four balances) are unique together. They are, and a singular test enforces it. Then I build `transaction_id` with `dbt_utils.generate_surrogate_key` over those 9 columns. That's the standard macro: it handles NULLs and separators, and it hashes with MD5. I deliberately keep the fraud labels out of the key, because a key should describe the transaction, not the answer. A `unique` test confirms it. The ID is stable between runs, which matters because I use it to break ties when ordering transactions within the same hour. When I changed the key, 15 transactions moved between priorities 3 and 4, which shows that the within-hour order is arbitrary, and I say so in the limitations.

**Q5. Why compute features per recipient and not per sender?**
> I profiled first. 99.85% of sender accounts transact exactly once, at most three times, so sender history is empty for nearly every row: the features would be 0 or NULL. Recipients repeat, up to 113 receipts, so their history carries information.

**Q6. Explain `txns_last_24h` and `avg_prior_amount`. Why RANGE for one and ROWS for the other?**
> RANGE defines the window by values of the ordering column. ROWS defines it by a count of physical rows. "Last 24 hours" is a span of time, so it uses `RANGE BETWEEN 23 PRECEDING AND CURRENT ROW` over the hourly `step`, which is 24 hourly buckets however many transactions fall in them. "Previous 20 transactions" is a count, so it uses `ROWS BETWEEN 20 PRECEDING AND 1 PRECEDING`, however far apart in time they are. RANGE also treats rows with the same step as peers and includes them together; ROWS steps through them one at a time.

**Q7. Why does `avg_prior_amount` exclude the current row?**
> The feature exists to ask "is this amount unusual for this recipient?" If the current amount is part of its own baseline, a large outlier drags the average toward itself. With 20 prior receipts averaging 1,000 and a new one of 100,000, excluding it gives 100× normal; including it gives about 17.5×. On a first transaction it would compare the amount to itself and look perfectly normal. It also matches what a reviewer knows at the time: only the history before the transaction.

**Q8. What happens on an account's first transaction? How do you handle the NULLs?**
> `txn_sequence` is 1, `txns_last_24h` is 0 (count over an empty frame is 0), and `avg_prior_amount` is NULL, because the average of nothing is NULL. That's 2.7 million rows, one per recipient, and a test checks the NULLs appear exactly there. I keep NULL in the intermediate model because "no history" is different from "history of zeros". In the mart I don't fill it with 0, which would divide by zero or flag every new account, or with the current amount, which would make the ratio 1 and hide the case. "First receipt" became a signal of its own instead: all 148 fraud cases in priority 3 were first receipts.

**Q9. What's your precision and recall, and what threshold would you pick?**
> The base rate is 0.129%. For the flag-count approach, no threshold works. At two or more flags I catch 97.6% of fraud, but only 0.63% of the 1.28 million flagged transactions are fraud. Raising it to three cuts the queue by 95%, but recall falls to 8.8% while precision only reaches 1.09%. I also tuned the thresholds on the first 70% of hours: the best setting catches 5.8% of fraud there and 4.7% on the later hours, so tuning doesn't rescue it. So I replaced counting with two specific rules: the review queue catches 99.4% of fraud at 82.7% precision, in 9,872 rows, and its recall holds on later hours (99.6%).

**Q10. Priorities 1 and 2 are 100% fraud. Isn't that suspicious?**
> Yes, and I'd say so before you asked. PaySim generates fraud by taking over an account and emptying it, so "the amount equals the balance exactly" is close to reading how the simulator works. Real fraud won't be that clean. What carries over is the method: measure each signal against the base rate, prefer specific rules over generic scores, and give reviewers a reason for every flag. My related project, ghost-transaction-detection, drops that signal for the same reason, and without it this queue catches 49.6% of fraud at 70.5% precision, or 49.4% at 62.6% on the training hours, which have the realistic base rate. That's the number I'd actually stand behind.

**Q11. How did you choose the rules? Couldn't you have overfitted?**
> Partly, yes, and I've measured how much. I found the two queue rules by exploring the labeled data across all hours, so their headline numbers are optimistic. I then added a temporal hold-out: thresholds are chosen on hours 1–520 and scored on 521–743. For the flag-count approach that's a clean test: 48 threshold settings, the best F1 on train chosen, and it holds its lift (20× → 19×) but catches under 6% of fraud either way. For the queue it's only a stability check, because I'd already seen the later hours when I chose the rules. Its recall holds, 99.4% → 99.6%. One trap: test hours have a 9× higher fraud rate, because legitimate volume collapses late in PaySim, so raw precision rises on test for everything. I compare recall and lift instead. A fully clean test would mean re-deriving the rules using only the early hours.

**Q12. What tests do you have, and what happens when one fails?**
> Two kinds. **47 data tests** check the real data:
> - built-in `not_null`, `unique`, `accepted_values` and `relationships`
> - a custom generic `non_negative`
> - singular tests: no duplicate rows, account-prefix business rules, NULLs only on first transactions, and the fraud label never appearing in a mart
> - a warn-level recall test on the queue
>
> And **5 unit tests** check the logic against hand-made rows: staging's cleaning and label guard, all four priorities and what must not be queued, the ratio's guards, each flag at its boundary, and the window features.
>
> On top of that, `scripts/check_readme_figures.py` re-runs the analyses and checks that every figure in the README's Findings still matches. Its first run caught a figure I'd missed after a model change.
>
> Every data test is a query that returns bad rows. I broke one on purpose by removing `DEBIT` from the accepted values. dbt reported `FAIL 1`, returned exit code 1, and gave the path to the compiled SQL. Running that SQL showed `DEBIT, 41432`. The data was right and the test was wrong, so I fixed the test. That's the judgment every failure needs.
>
> I also broke the logic on purpose: I made the 20-row average include the current row. The `window_features` unit test failed with a row-by-row diff: a recipient's first transaction got its own amount as a baseline instead of NULL. One row even matched by coincidence, which is why a unit test needs several rows. GitHub Actions runs the unit tests on every push, against a zero-row build of every model, because the data isn't on GitHub.

**Q13. Why DECIMAL and not FLOAT for money?**
> Floats store most decimals approximately, so sums drift and equality comparisons fail. My strongest rule is an exact equality, `amount = origin_balance_before`. On floats it could miss by a fraction of a cent. Exact decimals make it reliable. It also maps cleanly to BigQuery's `NUMERIC`.

**Q14. Why DuckDB, and how would you move to BigQuery?**
> BigQuery signup needed a card; DuckDB is a single local file and works the same way for dbt. I wrote the models to port: casts use dbt's cross-database type macros, the ID uses `dbt.hash` and `dbt.concat`, and the rest is standard SQL. Moving means:
> - loading the CSV with `bq load` instead of `read_csv`
> - switching to the `bigquery` target already sketched in `profiles.yml`
> - changing `count(*) filter (where ...)` to `countif(...)` in the analysis
>
> One catch: the transaction IDs would differ, because the two databases print decimals differently before hashing.

**Q15. What would you do with another week?**
> 1. Make the hold-out fully clean: re-derive the queue rules using only the first 70% of hours, then score the rest. Right now only the flag-count thresholds are chosen blind.
> 2. Incremental models, so daily runs only process new data, with a 24-hour lookback so the window features stay correct.
> 3. Reviewer feedback: record each decision and feed it back into rule evaluation.
> 4. Restrict access to the intermediate layer, which is now the only modelled place the fraud label lives.
> 5. Run it on real or more realistic data, where the rules would need re-deriving.

---

## 3. Five concepts you should understand but probably don't yet

**Honest preface.** This project was built quickly, and much of the code was written for you in one session. Interviewers don't test whether code exists; they test whether you can *defend decisions* and *handle a change you didn't expect*. Below are the five areas most likely to expose that, then a list of specific things you'd struggle to defend today.

### Concept 1: Window frames (ROWS vs RANGE, peers, the default frame)
- **Why it matters here:** two of the three features depend on it, and Q6 is close to guaranteed.
- **What you'd likely get wrong:** that writing `order by` in a window with **no** frame clause silently uses `RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`. Because that's RANGE, a running total includes every tied row at once. Also that `txns_last_24h`, because RANGE includes same-hour peers, can count a transaction that happened *later* in the same hour.
- **Read:** DuckDB documentation, "Window Functions" (framing section); BigQuery documentation, "Window function calls"; Markus Winand's modern-sql.com articles on window functions.
- **Self-test:** for steps `[1, 2, 2, 3]`, what does `count(*) over (order by step)` return on each row? (Answer: 1, 3, 3, 4. The two step-2 rows are peers.)

### Concept 2: Evaluation hygiene (base rates, precision/recall, overfitting, leakage)
- **Why it matters here:** your headline numbers are precision and recall, and they're flattering.
- **What you'd likely get wrong:** explaining *why* 82.7% precision isn't an achievement: rules tuned on the same labels they're scored on, plus simulator artifacts. Also explaining what **leakage** means: a feature using information that wouldn't exist at decision time. The same-hour peers in `txns_last_24h` are a mild form of it. Also why accuracy is meaningless at a 0.129% base rate: predicting "never fraud" scores 99.87%.
- **Read:** Google's Machine Learning Crash Course, the classification module on accuracy, precision and recall; Kaufman, Rosset & Perlich, "Leakage in Data Mining: Formulation, Detection, and Avoidance" (ACM TKDD, 2012).
- **Self-test:** if you chose a threshold on steps 1–500 and it scored 95% recall there but 60% on steps 501–743, what happened? (Overfitting, or a change in fraud patterns over time. The later number is the honest one.)

### Concept 3: How dbt actually works (compilation, the DAG, materializations, incremental)
- **Why it matters here:** "I used dbt" invites "how would you make this incremental?" You haven't built one.
- **What you'd likely get wrong:** that Jinja runs *before* SQL. You can't use a query result inside `{% if %}` without special macros. And how incremental models work: `materialized='incremental'`, `is_incremental()`, `unique_key`, and why window features need a **lookback**. To compute `txns_last_24h` for today's rows, you must also read the previous 23 hours, which already exist in the table.
- **Read:** dbt documentation: "About ref function", "Materializations", "Incremental models", "Jinja and macros", "Node selection syntax".
- **Self-test:** if `int_account_activity` were incremental and only processed new rows, why would `txn_sequence` be wrong? (`row_number()` would restart at 1 for each run's batch unless you include, or offset from, each recipient's earlier rows.)

### Concept 4: NULL and three-valued logic
- **Why it matters here:** half the subtle code handles NULLs: `coalesce(... > 5, false)`, `nullif`, the first-transaction test, `count(*)` vs `count(col)`.
- **What you'd likely get wrong:**
  - **Comparisons with NULL:** `NULL > 5`, `NULL = NULL` and `NULL != 1` all return NULL (unknown), not false.
  - **`where` drops unknowns:** it keeps only rows where the condition is *true*, so NULL rows silently disappear.
  - **`avg` ignores NULLs,** and `count(col)` skips them, while `count(*)` doesn't.
  - **Why the code is safe:** `(txn_sequence = 1) != (avg_prior_amount is null)` works because `is null` never returns NULL.
- **Read:** modern-sql.com, "Three-valued logic"; PostgreSQL documentation, "Comparison Functions and Operators" (on `IS NULL` and `IS DISTINCT FROM`).
- **Self-test:** what does `coalesce(NULL > 5, false)` return, and what would `flag_count` be for that row without the `coalesce`? (false; NULL, because `1 + NULL` is NULL.)

### Concept 5: Grain and surrogate keys
- **Why it matters here:** every model's **grain** (what one row represents) is "one transaction", and the hash key holds that together.
- **What you'd likely get wrong:**
  - why the key hashes the 9 transaction attributes but *not* the fraud labels (a key should describe the transaction, not the answer; an earlier version did hash the labels, which was a workaround)
  - what happens if two genuinely different but identical-looking transactions arrive (the duplicate test fails and the key breaks)
  - hash collisions: possible but negligible for MD5 at 6M rows
  - why the ID changes between DuckDB and BigQuery
  - what `dbt_utils.generate_surrogate_key` actually does: cast to text, replace NULLs with a placeholder, join with `'-'`, then MD5. And why the NULL placeholder matters even though every key column here is tested `not_null`: without it, a NULL in one column would make the whole concatenation NULL.
- **Read:** the dbt-utils package README, `generate_surrogate_key`; Kimball & Ross, *The Data Warehouse Toolkit*, the chapters on grain and surrogate keys.
- **Self-test:** a re-load accidentally appends the CSV twice. Which tests fail first? (`assert_stg_transactions_no_duplicate_rows` and `unique` on `transaction_id`. `dbt build` then skips everything downstream.)

### What you'd struggle to defend today (prepare these specifically)
1. **"How did you find the rules?"** By inspecting the labeled data across all hours; the original exploration was done in throwaway scripts. Say so honestly. The numbers it produced are now all in committed queries (`analyses/`), and the temporal hold-out shows the queue's recall holds on later hours. But be clear that for the queue rules this is a stability check, not a clean test (Q11).
2. **"100% precision."** Lead with the caveat (Q10). Never present it as a result. On the hold-out, test precision is 100% too, but only because late hours contain almost no legitimate transactions. Don't let anyone, including you, read that as the rules improving.
3. **The temporal hold-out's precision jump.** An interviewer will spot that every approach looks far more precise on test. Have the answer ready: the test base rate is 0.867% against 0.095% on train, so compare recall and lift (§1.13).
4. **Why dbt 1.11, not 1.12.** dbt-core 1.12 requires `dbt-core-experimental-parser`, which had no prebuilt Windows wheel, and the install hung. Pinning a version for a dependency problem is a normal, defensible engineering choice.
5. **Where the fraud label lives.** It stops at `int_account_activity`. Both marts leave it out, a test checks their actual columns, and evaluation joins back on `transaction_id`. Be ready for the follow-up: the intermediate table still holds it, so in production that layer needs restricted access.
6. **The arbitrary order within an hour.** `txn_sequence = 1`, and therefore priority 3, depends on a hash tiebreak when a recipient has several receipts in the same hour. It's deterministic but not chronological.
7. **Recipient-only features.** Defend it with the 99.85% single-use sender number, but admit it means no mule-chain detection.

---

## 4. What changes for real regulatory financial data

PaySim is clean, simulated, and has a perfect label. Real data has none of that. This section is about engineering and governance, not legal advice: requirements differ by jurisdiction and institution, so confirm them with the compliance team.

### Data and keys
- **Use the real transaction ID.** Delete the hash key, and test the natural key with `unique` and `not_null`. Expect replays and corrections: deduplicate in staging, for example keeping the latest version with `qualify row_number() over (partition by txn_id order by updated_at desc) = 1` (`QUALIFY` works in both DuckDB and BigQuery).
- **Use real timestamps, not hourly steps.** That removes the tie problem and needs a time-based RANGE frame:
  - DuckDB: `order by txn_ts range between interval 24 hours preceding and current row`
  - BigQuery only allows a numeric RANGE key: `order by unix_seconds(txn_ts) range between 86400 preceding and current row`
- **Normalise time zones** to UTC in staging, and **currencies**: store the original amount and currency, plus a converted amount with its FX rate and date.
- **Model reversals, refunds and chargebacks** explicitly, rather than as ordinary transactions.
- **Sender history will exist,** so add sender features alongside recipient ones, plus **network features** (money moving through a chain of accounts).

### Scale and freshness
- **Incremental models** for daily loads, with a lookback window so 24-hour and previous-20 features are correct at batch boundaries.
- **Partitioning and clustering** on BigQuery: `partition_by` transaction date and `cluster_by` account ID in the model config. This is the main cost control.
- **Source freshness:** add `loaded_at_field` and `freshness` to `sources.yml`, and run `dbt source freshness`, so stale data raises an alert instead of a quiet, empty queue.

### Privacy and access
- **Account IDs and names are personal data.** Tokenise or pseudonymise them where possible, restrict access by role (BigQuery policy tags give column-level security), and keep real values out of docs, tests and screenshots.
- **Secrets never go in the repo:** service-account keys come in via `env_var()` (the `profiles.yml` already does this) with least-privilege accounts. Keep the `.gitignore` credential rules.
- **Retention:** keep records for the required period (often five years for AML records in many jurisdictions; check yours) and be able to delete them afterwards.

### Rules, labels and evaluation
- **Labels arrive late and are biased.** Confirmed fraud comes from investigations and chargebacks, weeks later, and only for cases someone reviewed. Recall on unreviewed transactions can't be measured directly; sample them for quality checks.
- **Evaluate on later time periods,** never on the data the rules were chosen from.
- **Tie rules to documented typologies:** account takeover, mule activity, structuring (deliberately keeping amounts under reporting thresholds), rapid movement in and out of an account. Write down each rule's rationale, its threshold, and who approved it.
- **Version the rules and record which version produced each alert:** add `rule_version` and `alert_created_at` columns. A regulator or auditor may ask why a transaction was or wasn't flagged on a given date.
- **Model governance:** many banks treat rule-based monitoring as a model, subject to model-risk review (in the US, for example, Federal Reserve guidance SR 11-7). Expect independent validation and change control.

### The reviewer workflow
- **Don't re-alert the same transaction every run.** Make the queue append-only, using an incremental model keyed on `transaction_id`, and join reviewer decisions from the case-management system.
- **Keep outcomes away from reviewers.** This project already keeps `is_fraud` out of both marts, enforced by a test. In production, apply the same rule to every outcome field (case decisions, chargebacks), and restrict access to the layers that do hold them.
- **Feed reviewer decisions back** into rule evaluation, so precision is measured on real outcomes.

### Operations
- **Separate dev and prod targets** (different schemas or projects) in `profiles.yml`.
- **CI:** this project's CI already runs on every push, but only a zero-row build (`dbt build --empty`) plus unit tests, because the data can't live on GitHub. With real data you'd run `dbt build` against a CI copy of the warehouse on every pull request. "Slim CI" (`--select state:modified+`) builds and tests only what changed and everything downstream.
- **Scheduling and alerting:** an orchestrator (dbt Cloud, Airflow, Dagster or similar) runs the pipeline and alerts on failures. Treat a test failure in prod as an incident, not a log line.
- **Model contracts** (`contract: {enforced: true}` in YAML) on the reviewer-facing mart, so a column change can't silently break the case-management system that reads it.
