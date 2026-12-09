{#
  Shared column descriptions. Each column is described once here and reused in
  every model's schema.yml with  description: "{{ doc('<name>') }}",
  so a wording change updates every model's documentation at once.
#}

{% docs transaction_id %}
Surrogate key from dbt_utils.generate_surrogate_key: an md5 hash of the 9
transaction attributes (step, type, amount, both account IDs, all four balances),
because PaySim has no ID. The fraud labels are not part of it. Stable across runs. It differs between DuckDB and BigQuery, because the two print
decimals differently before hashing; it is unique within each.
{% enddocs %}

{% docs step %}
Simulation hour (1 step = 1 hour; 1 to 743 in this data, about 31 days).
{% enddocs %}

{% docs transaction_type %}
Upper-cased, trimmed transaction type: PAYMENT, TRANSFER, CASH_OUT, CASH_IN or DEBIT.
Fraud only occurs in TRANSFER and CASH_OUT.
{% enddocs %}

{% docs amount %}
Transaction amount, as an exact decimal (never a float), so equality checks are reliable.
{% enddocs %}

{% docs origin_account_id %}
Sending account. Always a customer (prefix C). 99.85% of senders transact exactly once.
{% enddocs %}

{% docs origin_balance_before %}
Sender's balance before the transaction.
{% enddocs %}

{% docs origin_balance_after %}
Sender's balance after the transaction. PaySim's sender balances often don't add up
(before − amount ≠ after) on legitimate rows, so don't treat a mismatch as a signal.
{% enddocs %}

{% docs dest_account_id %}
Receiving account: prefix C is a customer, M is a merchant. Merchants only ever
receive PAYMENTs. Window features are partitioned by this column.
{% enddocs %}

{% docs dest_balance_before %}
Recipient's balance before the transaction. Always 0 for merchants (not recorded).
{% enddocs %}

{% docs dest_balance_after %}
Recipient's balance after the transaction. Always 0 for merchants (not recorded).
{% enddocs %}

{% docs is_fraud %}
True if the simulator generated this transaction as fraud. Used only to evaluate
rules, never as an input to them; production data would not have it, and reviewers
should not see it, so it stops here: neither mart carries it (a test enforces this),
and evaluation queries join back on transaction_id. In staging, NULL would mean the raw value was not 0 or 1, which
the not_null test catches.
{% enddocs %}

{% docs is_flagged_fraud %}
True if the simulator's own rule flagged it (transfers over 200,000). It catches 16
of 8,213 fraud cases (0.2%), so it's kept only as a baseline for comparison.
{% enddocs %}

{% docs txn_sequence %}
1-based position of this transaction in the recipient's history, ordered by step
then transaction_id. 1 = the recipient's first-ever receipt. Within the same hour
the order is consistent but arbitrary: PaySim doesn't record which came first.
{% enddocs %}

{% docs txns_last_24h %}
Number of OTHER transactions to the same recipient in this hour and the 23 before it
(a RANGE window over step). Includes same-hour transactions that may have happened
later within the hour. 0 when there are none, never NULL.
{% enddocs %}

{% docs avg_prior_amount %}
Average amount of the recipient's previous up-to-20 transactions, excluding this one
(a ROWS window ending 1 PRECEDING). NULL on the recipient's first transaction, when
there is no history.
{% enddocs %}

{% docs amount_vs_prior_avg %}
amount / avg_prior_amount. NULL unless the recipient has 3+ prior transactions (too
little history to compare otherwise), and NULL if that average is 0 (nullif guard;
BigQuery's safe_divide does the same).
{% enddocs %}
