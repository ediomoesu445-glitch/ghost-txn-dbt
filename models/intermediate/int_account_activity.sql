-- Intermediate: each transaction plus behavioural features of the RECEIVING
-- account (dest_account_id), as of that transaction.
--
-- Why the recipient: in PaySim, sending accounts almost never repeat
-- (99.85% send exactly once), so per-sender history is empty. Recipients do
-- repeat (up to 113 receipts), and a recipient suddenly receiving many or
-- unusually large transfers is the classic mule-account pattern.
--
-- Ordering: step is only hour-precise, and 249k (recipient, hour) pairs hold
-- 2+ transactions. transaction_id breaks those ties so the order (and so
-- txn_sequence / the 20-row window) is the same on every run. Within an hour
-- that order is arbitrary: PaySim doesn't record which came first.
--
-- Materialized as a table via dbt_project.yml (intermediate: +materialized: table).
-- Window syntax here is standard SQL and runs unchanged on BigQuery.

with

transactions as (

    select * from {{ ref('stg_transactions') }}

),

features as (

    select
        transactions.*,

        -- 1. Position in this recipient's history: 1 = first receipt.
        --    row_number() has no frame; it just counts in the window's order.
        row_number() over (
            partition by dest_account_id
            order by step, transaction_id
        ) as txn_sequence,

        -- 2. Other receipts in the last 24 hours. RANGE: the frame is defined by
        --    step VALUES (hours), not by a number of rows. step is an hour
        --    bucket, so "last 24 hours" = this hour plus the 23 before it.
        --    RANGE includes every row in the current hour (peers), and minus 1
        --    removes this transaction itself. Count over an empty frame is 0.
        count(*) over (
            partition by dest_account_id
            order by step
            range between 23 preceding and current row
        ) - 1 as txns_last_24h,

        -- 3. Average of this recipient's previous 20 amounts, current excluded.
        --    ROWS: the frame is a number of physical rows, whatever their time
        --    gaps. Ends at 1 PRECEDING so the transaction being judged isn't
        --    part of its own baseline. NULL on the first receipt (no history).
        --    Cast because avg() of a decimal returns a float on DuckDB.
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
