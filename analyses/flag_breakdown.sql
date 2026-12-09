-- Per-flag and per-rule breakdown behind the explanations in findings.md and
-- the README: each flag on its own, the loose vs exact drain rule, the two
-- flag combinations quoted, and how much fraud goes to quiet recipients.
-- An analysis: dbt compiles it (ref() works) but never builds it.
-- Compile:  dbt compile --select flag_breakdown
--
-- Portable SQL (sum(case ...) instead of FILTER). is_fraud is used only to score.

with

-- fct_flagged_transactions doesn't carry the fraud label; join back for it
txns as (

    select flagged.*, activity.is_fraud
    from {{ ref('fct_flagged_transactions') }} as flagged
    join {{ ref('int_account_activity') }} as activity
      on flagged.transaction_id = activity.transaction_id

),

totals as (

    select sum(case when is_fraud then 1 else 0 end) as fraud_total
    from txns

),

measures as (

    -- each flag on its own
    select 'flag_amount_spike' as measure,
           sum(case when flag_amount_spike then 1 else 0 end) as flagged,
           sum(case when flag_amount_spike and is_fraud then 1 else 0 end) as fraud_caught
    from txns
    union all
    select 'flag_high_velocity',
           sum(case when flag_high_velocity then 1 else 0 end),
           sum(case when flag_high_velocity and is_fraud then 1 else 0 end)
    from txns
    union all
    select 'flag_origin_drained',
           sum(case when flag_origin_drained then 1 else 0 end),
           sum(case when flag_origin_drained and is_fraud then 1 else 0 end)
    from txns
    union all
    select 'flag_risky_type',
           sum(case when flag_risky_type then 1 else 0 end),
           sum(case when flag_risky_type and is_fraud then 1 else 0 end)
    from txns

    -- the loose drain flag vs the exact drain rule used by mart_review_queue
    union all
    select 'risky type AND balance after = 0 (loose drain)',
           sum(case when flag_risky_type and flag_origin_drained then 1 else 0 end),
           sum(case when flag_risky_type and flag_origin_drained and is_fraud then 1 else 0 end)
    from txns
    union all
    select 'risky type AND amount = balance before (exact drain)',
           sum(case when flag_risky_type and origin_balance_before > 0
                     and amount = origin_balance_before then 1 else 0 end),
           sum(case when flag_risky_type and origin_balance_before > 0
                     and amount = origin_balance_before and is_fraud then 1 else 0 end)
    from txns

    -- the two flag combinations quoted in findings.md
    union all
    select 'combination: risky type + drained only',
           sum(case when flag_risky_type and flag_origin_drained
                     and not flag_amount_spike and not flag_high_velocity then 1 else 0 end),
           sum(case when flag_risky_type and flag_origin_drained
                     and not flag_amount_spike and not flag_high_velocity and is_fraud then 1 else 0 end)
    from txns
    union all
    select 'combination: risky type + drained + velocity (no spike)',
           sum(case when flag_risky_type and flag_origin_drained
                     and flag_high_velocity and not flag_amount_spike then 1 else 0 end),
           sum(case when flag_risky_type and flag_origin_drained
                     and flag_high_velocity and not flag_amount_spike and is_fraud then 1 else 0 end)
    from txns

    -- fraud going to quiet recipients (no other receipts in 24h), TRANSFER/CASH_OUT
    union all
    select 'quiet recipient (0 other receipts in 24h), risky types',
           sum(case when flag_risky_type and txns_last_24h = 0 then 1 else 0 end),
           sum(case when flag_risky_type and txns_last_24h = 0 and is_fraud then 1 else 0 end)
    from txns

    -- base rate, for comparison
    union all
    select 'base rate (every transaction)', count(*), sum(case when is_fraud then 1 else 0 end)
    from txns

)

select
    measures.measure,
    measures.flagged,
    measures.fraud_caught,
    round(100.0 * measures.fraud_caught / nullif(measures.flagged, 0), 3) as precision_pct,
    round(100.0 * measures.fraud_caught / totals.fraud_total, 1)          as recall_pct
from measures
cross join totals
