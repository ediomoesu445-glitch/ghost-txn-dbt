-- Singular test: account ID business rules observed in PaySim.
--   1. Senders are always customers (prefix C).
--   2. The recipient is a merchant (prefix M) exactly when the type is PAYMENT.
-- Uses LIKE rather than regex so it runs unchanged on DuckDB and BigQuery.
-- Returns rule-breaking rows; zero rows = pass.

select *
from {{ ref('stg_transactions') }}
where origin_account_id not like 'C%'
   or (dest_account_id like 'M%') != (transaction_type = 'PAYMENT')
