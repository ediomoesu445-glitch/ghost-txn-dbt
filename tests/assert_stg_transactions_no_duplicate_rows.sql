-- Singular test: no two transactions may share all 9 key attributes.
-- PaySim has no transaction ID, so transaction_id is a hash of exactly these
-- columns (stg_transactions.sql); this test guarantees that hash can be unique.
-- The labels is_fraud and is_flagged_fraud are deliberately not included.
-- Returns each duplicated combination with its count; zero rows = pass.

select
    step,
    transaction_type,
    amount,
    origin_account_id,
    origin_balance_before,
    origin_balance_after,
    dest_account_id,
    dest_balance_before,
    dest_balance_after,
    count(*) as occurrences
from {{ ref('stg_transactions') }}
group by
    step,
    transaction_type,
    amount,
    origin_account_id,
    origin_balance_before,
    origin_balance_after,
    dest_account_id,
    dest_balance_before,
    dest_balance_after
having count(*) > 1
