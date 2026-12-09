-- Singular test (warning only): the review queue must catch at least 95% of
-- known fraud. Guards the rules against regressions when they're edited.
-- Measured at 99.4% when the rules were written.
-- Returns one row (the shortfall) when recall drops below 95%.

{{ config(severity = 'warn') }}

with

all_fraud as (

    select count(*) as fraud_total
    from {{ ref('int_account_activity') }}
    where is_fraud

),

-- the queue doesn't carry the fraud label, so join back to get it
caught as (

    select count(*) as fraud_caught
    from {{ ref('mart_review_queue') }} as queue
    join {{ ref('int_account_activity') }} as activity
      on queue.transaction_id = activity.transaction_id
    where activity.is_fraud

)

-- nullif: with no fraud at all (e.g. CI's empty build) recall is NULL, so the
-- test returns no row instead of dividing by zero (an error on BigQuery).
select
    fraud_caught,
    fraud_total,
    1.0 * fraud_caught / nullif(fraud_total, 0) as recall
from all_fraud
cross join caught
where 1.0 * fraud_caught / nullif(fraud_total, 0) < 0.95
