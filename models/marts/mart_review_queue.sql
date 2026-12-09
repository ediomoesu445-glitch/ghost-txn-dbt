-- Mart: the human review queue. One row per transaction that needs review,
-- with the rule(s) that fired, a priority, and context for the reviewer.
--
-- The fraud label (is_fraud) is deliberately NOT in this table: reviewers must
-- not see it, and nothing here uses it. Evaluation queries join back to
-- int_account_activity on transaction_id to get it.
--
-- Rules:
--   flag_account_drained        sender sends exactly their whole balance
--   flag_dest_balance_unchanged money arrives but the recipient's balance is 0
--                               before and after (the funds don't land)
-- Both apply only to TRANSFER and CASH_OUT: the account-takeover pattern is
-- "transfer the money out, then cash it out". (Recipients of these types are
-- always customer accounts, whose balances are recorded; merchant balances
-- are always 0, which would make the second rule meaningless for PAYMENT.)
--
-- Measured on PaySim: 9,872 flagged, 8,166 of 8,213 fraud caught (99.4%),
-- 82.7% of the queue is fraud. The drain rule is close to how the PaySim
-- simulator generates fraud, so expect much weaker numbers on real data.
--
-- The window features from int_account_activity are deliberately NOT
-- triggers (alone they flag 84k-1.2M rows at <1% precision). They are shown to
-- the reviewer as context instead.
--
-- Materialized as a table via dbt_project.yml (marts: +materialized: table).

with

activity as (

    select * from {{ ref('int_account_activity') }}

),

flagged as (

    select
        activity.*,

        -- exact equality is safe because amounts are exact decimals (staging)
        (
            transaction_type in ('TRANSFER', 'CASH_OUT')
            and origin_balance_before > 0
            and amount = origin_balance_before
        ) as flag_account_drained,

        (
            transaction_type in ('TRANSFER', 'CASH_OUT')
            and amount > 0
            and dest_balance_before = 0
            and dest_balance_after = 0
        ) as flag_dest_balance_unchanged

    from activity

),

review_queue as (

    select
        -- what to review, in what order, and why
        transaction_id,
        -- Priority 3 vs 4 uses the recipient's history: on PaySim every fraud
        -- case among "funds did not land" rows went to a brand-new recipient
        -- (148 of 148), against 39% of the legitimate ones (660 of 1,706).
        case
            when flag_account_drained and flag_dest_balance_unchanged then 1
            when flag_account_drained then 2
            when txn_sequence = 1 then 3
            else 4
        end as review_priority,
        case
            when flag_account_drained and flag_dest_balance_unchanged
                then 'Sender account drained; funds did not land in recipient balance'
            when flag_account_drained
                then 'Sender account drained to zero'
            when txn_sequence = 1
                then 'Funds did not land in recipient balance; first-ever receipt for recipient'
            else 'Funds did not land in recipient balance'
        end as review_reason,
        flag_account_drained,
        flag_dest_balance_unchanged,

        -- the transaction
        step,
        transaction_type,
        amount,
        origin_account_id,
        origin_balance_before,
        origin_balance_after,
        dest_account_id,
        dest_balance_before,
        dest_balance_after,

        -- recipient history, as context for the reviewer
        (txn_sequence = 1) as is_first_receipt,
        txn_sequence as recipient_txn_sequence,
        txns_last_24h as recipient_txns_last_24h,
        avg_prior_amount as recipient_avg_prior_amount,
        -- ratio only with 3+ prior receipts (an average of 1-2 values is
        -- noise) and nullif() guards against dividing by a zero average
        case
            when txn_sequence > 3
                then cast(amount / nullif(avg_prior_amount, 0) as {{ dbt.type_numeric() }})
        end as amount_vs_prior_avg,

        -- the simulator's own rule, kept as a baseline for comparison
        -- (is_fraud is intentionally omitted: see the header comment)
        is_flagged_fraud

    from flagged
    where flag_account_drained or flag_dest_balance_unchanged

)

select * from review_queue
