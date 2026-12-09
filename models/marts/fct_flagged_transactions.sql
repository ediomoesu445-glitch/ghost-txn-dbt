-- Fact: every transaction (6.3M rows) with four boolean risk flags and a
-- flag_count total. Used to measure precision/recall at each flag_count
-- threshold (see analyses/flag_count_precision.sql and findings.md).
-- mart_review_queue is the reviewer-facing queue; this is the scoring table.
--
-- "Account" = the receiving account (dest_account_id), as in
-- int_account_activity: PaySim senders almost never transact twice.
--
-- The fraud label (is_fraud) is deliberately NOT in this table and no flag
-- reads it. Evaluation queries join back to int_account_activity on
-- transaction_id to get it.
-- Materialized as a table via dbt_project.yml (marts: +materialized: table).

with

activity as (

    select * from {{ ref('int_account_activity') }}

),

with_ratio as (

    select
        activity.*,
        -- Divide-by-zero guard. nullif(x, 0) turns a zero denominator into
        -- NULL, and anything / NULL is NULL instead of an error.
        -- BIGQUERY EQUIVALENT: safe_divide(amount, avg_prior_amount)
        -- (nullif also works on BigQuery; safe_divide is just shorter).
        -- Only computed with 3+ prior receipts: an average of 1-2 values
        -- isn't a "normal" to compare against.
        case
            when txn_sequence > 3
                then amount / nullif(avg_prior_amount, 0)
        end as amount_vs_prior_avg
    from activity

),

flagged as (

    select
        with_ratio.*,

        -- 1. Amount more than 5x the recipient's normal. NULL ratio (no
        --    history, or a zero average) means "can't tell", which counts as
        --    not flagged: coalesce so the flag is always true/false.
        coalesce(amount_vs_prior_avg > 5, false) as flag_amount_spike,

        -- 2. More than 10 other receipts in the last 24 hours.
        txns_last_24h > 10 as flag_high_velocity,

        -- 3. Sender's balance went from positive to exactly zero.
        (origin_balance_before > 0 and origin_balance_after = 0) as flag_origin_drained,

        -- 4. The two types where account-takeover money moves.
        transaction_type in ('TRANSFER', 'CASH_OUT') as flag_risky_type

    from with_ratio

),

final as (

    select
        transaction_id,
        step,
        transaction_type,
        amount,
        origin_account_id,
        origin_balance_before,
        origin_balance_after,
        dest_account_id,
        dest_balance_before,
        dest_balance_after,

        txn_sequence,
        txns_last_24h,
        avg_prior_amount,
        amount_vs_prior_avg,

        flag_amount_spike,
        flag_high_velocity,
        flag_origin_drained,
        flag_risky_type,

        -- cast(boolean as integer): true -> 1, false -> 0.
        -- BIGQUERY: same syntax works (cast(x as int64) via dbt.type_int()).
        cast(flag_amount_spike   as {{ dbt.type_int() }})
      + cast(flag_high_velocity  as {{ dbt.type_int() }})
      + cast(flag_origin_drained as {{ dbt.type_int() }})
      + cast(flag_risky_type     as {{ dbt.type_int() }}) as flag_count,

        -- the simulator's own rule, kept as a baseline for comparison
        is_flagged_fraud

    from flagged

)

select * from final
