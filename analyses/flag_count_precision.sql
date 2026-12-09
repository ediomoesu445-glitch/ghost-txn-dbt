-- Precision and recall at each flag_count, and cumulatively at each
-- threshold ("review everything with flag_count >= N").
-- An analysis: dbt compiles it (ref() works) but never builds it.
-- Compile:  dbt compile --select flag_count_precision
-- Output:   target/compiled/ghost_txn/analyses/flag_count_precision.sql
--
-- DUCKDB-SPECIFIC: count(*) filter (where is_fraud)
-- BIGQUERY EQUIVALENT: countif(is_fraud)

with

by_level as (

    -- fct_flagged_transactions doesn't carry the fraud label; join back for it
    select
        flagged.flag_count,
        count(*)                                   as txns,
        count(*) filter (where activity.is_fraud)  as fraud
    from {{ ref('fct_flagged_transactions') }} as flagged
    join {{ ref('int_account_activity') }} as activity
      on flagged.transaction_id = activity.transaction_id
    group by flagged.flag_count

),

cumulative as (

    select
        flag_count,
        txns,
        fraud,
        -- running totals from the highest flag_count down = "this level or above"
        sum(txns)  over (order by flag_count desc
                         rows between unbounded preceding and current row) as txns_at_or_above,
        sum(fraud) over (order by flag_count desc
                         rows between unbounded preceding and current row) as fraud_at_or_above,
        sum(fraud) over ()                                                 as fraud_total
    from by_level

)

select
    flag_count,
    txns,
    fraud,
    round(100.0 * fraud / txns, 3)                          as precision_pct,
    txns_at_or_above                                         as flagged_if_threshold,
    fraud_at_or_above                                        as fraud_caught_if_threshold,
    round(100.0 * fraud_at_or_above / txns_at_or_above, 3)  as precision_at_threshold_pct,
    round(100.0 * fraud_at_or_above / fraud_total, 1)       as recall_at_threshold_pct
from cumulative
order by flag_count desc
