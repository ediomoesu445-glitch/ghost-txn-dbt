-- Temporal hold-out: choose thresholds on the earlier 70% of hours, evaluate
-- on the later 30%.
--   train = step 1-520   (520 of 743 hours)
--   test  = step 521-743
-- An analysis: dbt compiles it (ref() works) but never builds it.
-- Compile:  dbt compile --select temporal_holdout
--
-- 1. Flag-count approach: grid-search the three thresholds on TRAIN only
--      spike multiplier  (amount > N x recipient's prior average): 2, 3, 5, 10
--      velocity cutoff   (more than N receipts in 24h):            5, 10, 20
--      flag_count cutoff (review if at least N flags):             1, 2, 3, 4
--    pick the combination with the best F1 on train, then score it on test.
--    The current defaults (5x, >10, >=2) are reported on both splits too.
-- 2. Review queue: its rules have no numeric thresholds. They were chosen by
--    looking at all hours, so this is a stability check, not a clean test.
--
-- Portable SQL (union all instead of VALUES lists; no FILTER clause), so it
-- runs unchanged on BigQuery. is_fraud is used only to score, never to flag.

with

-- the marts don't carry the fraud label; join back to int_account_activity for it
txns as (

    select
        case when flagged.step <= 520 then 'train' else 'test' end as split,
        activity.is_fraud,
        flagged.amount_vs_prior_avg,
        flagged.txns_last_24h,
        flagged.flag_origin_drained,
        flagged.flag_risky_type
    from {{ ref('fct_flagged_transactions') }} as flagged
    join {{ ref('int_account_activity') }} as activity
      on flagged.transaction_id = activity.transaction_id

),

split_totals as (

    select
        split,
        count(*)                                  as txns_total,
        sum(case when is_fraud then 1 else 0 end) as fraud_total
    from txns
    group by split

),

-- threshold grid: 4 x 3 x 4 = 48 combinations
spike_options as (
    select 2 as spike_x union all select 3 union all select 5 union all select 10
),
velocity_options as (
    select 5 as velocity_min union all select 10 union all select 20
),
flag_options as (
    select 1 as min_flags union all select 2 union all select 3 union all select 4
),
grid as (
    select spike_x, velocity_min, min_flags
    from spike_options
    cross join velocity_options
    cross join flag_options
),

-- every transaction scored under every combination
scored as (

    select
        grid.spike_x,
        grid.velocity_min,
        grid.min_flags,
        txns.split,
        txns.is_fraud,
        (case when coalesce(txns.amount_vs_prior_avg > grid.spike_x, false) then 1 else 0 end
       + case when txns.txns_last_24h > grid.velocity_min then 1 else 0 end
       + case when txns.flag_origin_drained then 1 else 0 end
       + case when txns.flag_risky_type then 1 else 0 end) as flag_count
    from txns
    cross join grid

),

grid_results as (

    select
        scored.spike_x,
        scored.velocity_min,
        scored.min_flags,
        scored.split,
        sum(case when scored.flag_count >= scored.min_flags then 1 else 0 end) as flagged,
        sum(case when scored.flag_count >= scored.min_flags and scored.is_fraud then 1 else 0 end) as fraud_caught
    from scored
    group by scored.spike_x, scored.velocity_min, scored.min_flags, scored.split

),

grid_metrics as (

    select
        grid_results.*,
        split_totals.fraud_total,
        1.0 * fraud_caught / nullif(flagged, 0)    as precision_rate,
        1.0 * fraud_caught / split_totals.fraud_total as recall_rate
    from grid_results
    join split_totals on grid_results.split = split_totals.split

),

-- choose on TRAIN only: best F1, ties broken by precision
chosen as (

    select spike_x, velocity_min, min_flags
    from (
        select
            spike_x, velocity_min, min_flags,
            row_number() over (
                order by
                    2 * precision_rate * recall_rate
                        / nullif(precision_rate + recall_rate, 0) desc,
                    precision_rate desc
            ) as rank_on_train
        from grid_metrics
        where split = 'train'
    ) ranked
    where rank_on_train = 1

),

flag_count_rows as (

    select
        'flag count: chosen on train ('
            || cast(m.spike_x as {{ dbt.type_string() }}) || 'x spike, >'
            || cast(m.velocity_min as {{ dbt.type_string() }}) || ' in 24h, >='
            || cast(m.min_flags as {{ dbt.type_string() }}) || ' flags)' as approach,
        m.split, m.flagged, m.fraud_caught, m.fraud_total
    from grid_metrics m
    join chosen c
      on m.spike_x = c.spike_x and m.velocity_min = c.velocity_min and m.min_flags = c.min_flags

    union all

    select
        'flag count: current defaults (5x spike, >10 in 24h, >=2 flags)',
        split, flagged, fraud_caught, fraud_total
    from grid_metrics
    where spike_x = 5 and velocity_min = 10 and min_flags = 2

),

queue as (

    select
        case when q.step <= 520 then 'train' else 'test' end as split,
        activity.is_fraud,
        q.flag_dest_balance_unchanged
    from {{ ref('mart_review_queue') }} q
    join {{ ref('int_account_activity') }} as activity
      on q.transaction_id = activity.transaction_id

),

queue_rows as (

    select
        'review queue: both rules' as approach,
        queue.split,
        count(*) as flagged,
        sum(case when queue.is_fraud then 1 else 0 end) as fraud_caught,
        max(split_totals.fraud_total) as fraud_total
    from queue
    join split_totals on queue.split = split_totals.split
    group by queue.split

    union all

    select
        'review queue: without exact-drain rule',
        queue.split,
        count(*),
        sum(case when queue.is_fraud then 1 else 0 end),
        max(split_totals.fraud_total)
    from queue
    join split_totals on queue.split = split_totals.split
    where queue.flag_dest_balance_unchanged
    group by queue.split

),

base_rows as (

    select
        'base rate (every transaction)' as approach,
        split, txns_total as flagged, fraud_total as fraud_caught, fraud_total
    from split_totals

),

combined as (

    select * from base_rows
    union all select * from flag_count_rows
    union all select * from queue_rows

)

select
    approach,
    split,
    flagged,
    fraud_caught,
    fraud_total,
    round(100.0 * fraud_caught / nullif(flagged, 0), 3) as precision_pct,
    round(100.0 * fraud_caught / fraud_total, 1)        as recall_pct
from combined
order by approach, case split when 'train' then 1 else 2 end
