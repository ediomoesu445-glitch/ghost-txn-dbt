-- depends_on: {{ ref('mart_review_queue') }}
-- depends_on: {{ ref('fct_flagged_transactions') }}
-- (These two lines declare the dependencies. dbt finds ref() calls while
--  parsing, but the ones below sit inside `if execute`, which parsing skips.)

-- Singular test: the fraud label must never appear in a mart.
-- Reviewers work from the marts, so the answer can't be in them. Evaluation
-- queries get is_fraud from int_account_activity instead.
-- Returns the name of each mart that has an is_fraud column; zero rows = pass.

{#- Jinja runs before the SQL. `execute` is false while dbt only parses the
    project, when the tables may not exist yet, so the column lookup is skipped
    then. -#}
{%- set marts_with_label = [] -%}
{%- if execute -%}
    {%- for mart in ['mart_review_queue', 'fct_flagged_transactions'] -%}
        {#- ask the warehouse for the mart's actual columns (works on any adapter) -#}
        {%- for column in adapter.get_columns_in_relation(ref(mart)) -%}
            {%- if column.name | lower == 'is_fraud' -%}
                {%- do marts_with_label.append(mart) -%}
            {%- endif -%}
        {%- endfor -%}
    {%- endfor -%}
{%- endif %}

{% if marts_with_label %}
    {#- one row per offending mart -#}
    {%- for mart in marts_with_label %}
select '{{ mart }}' as mart_with_fraud_label
        {%- if not loop.last %} union all {% endif -%}
    {% endfor %}
{% else %}
    {#- no offenders: a query that returns zero rows -#}
select cast(null as {{ dbt.type_string() }}) as mart_with_fraud_label
where 1 = 0
{% endif %}
