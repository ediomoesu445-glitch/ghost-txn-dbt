-- Singular test: avg_prior_amount is NULL exactly on a recipient's first
-- transaction, and never otherwise. A NULL anywhere else would mean the window
-- frame or ordering is wrong; a value on txn_sequence = 1 would mean the
-- current row leaked into its own baseline.
-- Returns rule-breaking rows; zero rows = pass.

select
    transaction_id,
    dest_account_id,
    txn_sequence,
    avg_prior_amount
from {{ ref('int_account_activity') }}
where (txn_sequence = 1) != (avg_prior_amount is null)
