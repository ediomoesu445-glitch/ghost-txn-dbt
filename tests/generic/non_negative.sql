-- Custom generic test: fails for any row where the column is negative.
-- Use it in YAML like a built-in test:  data_tests: [non_negative]
-- Like every dbt test, it selects the BAD rows; zero rows returned = pass.
-- NULLs are ignored here on purpose (not_null is a separate test).

{% test non_negative(model, column_name) %}

select {{ column_name }}
from {{ model }}
where {{ column_name }} < 0

{% endtest %}
