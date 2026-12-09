-- Every review-queue figure quoted in README.md, STUDY.md and findings.md.
-- An analysis: dbt compiles it (ref() works) but never builds it.
-- Compile:  dbt compile --select review_queue_performance
-- Output:   target/compiled/ghost_txn/analyses/review_queue_performance.sql
--
-- Portable: sum(case when ... then 1 else 0 end) instead of DuckDB's
-- count(*) filter (where ...), so this runs unchanged on BigQuery.
-- is_fraud is used here ONLY to evaluate the rules, never to choose rows.

with

all_txns as (

    select
        count(*)                                                as txns_total,
        sum(case when is_fraud then 1 else 0 end)               as fraud_total,
        sum(case when is_flagged_fraud then 1 else 0 end)       as sim_flagged,
        sum(case when is_flagged_fraud and is_fraud then 1 else 0 end) as sim_caught
    from {{ ref('int_account_activity') }}

),

-- the queue doesn't carry the fraud label; join back to get it for scoring
queue as (

    select queue.*, activity.is_fraud
    from {{ ref('mart_review_queue') }} as queue
    join {{ ref('int_account_activity') }} as activity
      on queue.transaction_id = activity.transaction_id

),

-- 1. each priority on its own
by_priority as (

    select
        'priority ' || cast(review_priority as {{ dbt.type_string() }}) as measure,
        count(*)                                  as flagged,
        sum(case when is_fraud then 1 else 0 end) as fraud_caught
    from queue
    group by review_priority

),

-- 2. the whole queue
whole_queue as (

    select
        'whole queue (both rules)'                as measure,
        count(*)                                  as flagged,
        sum(case when is_fraud then 1 else 0 end) as fraud_caught
    from queue

),

-- 3. what's left if the exact-drain rule (a PaySim artifact) is dropped
without_drain as (

    select
        'without exact-drain rule'                as measure,
        count(*)                                  as flagged,
        sum(case when is_fraud then 1 else 0 end) as fraud_caught
    from queue
    where flag_dest_balance_unchanged

),

-- 4. baseline: the simulator's own rule (isFlaggedFraud)
simulator_rule as (

    select
        'simulator isFlaggedFraud'                as measure,
        sim_flagged                               as flagged,
        sim_caught                                as fraud_caught
    from all_txns

),

combined as (

    select * from by_priority
    union all select * from whole_queue
    union all select * from without_drain
    union all select * from simulator_rule

)

select
    combined.measure,
    combined.flagged,
    combined.fraud_caught,
    round(100.0 * combined.fraud_caught / nullif(combined.flagged, 0), 1) as precision_pct,
    round(100.0 * combined.fraud_caught / all_txns.fraud_total, 1)        as recall_pct
from combined
cross join all_txns
order by combined.measure
