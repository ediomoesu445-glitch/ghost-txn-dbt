-- Staging: one row per PaySim transaction, cleaned and renamed.
-- Rules for this layer: rename, cast, standardise. No business logic, no joins,
-- no filtering; those belong in intermediate/ and marts/.
--
-- Casts use dbt's cross-database type macros (dbt.type_*) so this file compiles
-- to correct types on DuckDB and BigQuery without edits.

with

source as (

    select * from {{ source('paysim', 'raw_transactions') }}

),

renamed as (

    select
        -- time
        cast(step as {{ dbt.type_int() }})                       as step,

        -- what kind of transaction
        upper(trim(cast(type as {{ dbt.type_string() }})))       as transaction_type,

        -- money (exact numeric, never float)
        cast(amount as {{ dbt.type_numeric() }})                 as amount,

        -- sending side
        trim(cast(nameOrig as {{ dbt.type_string() }}))          as origin_account_id,
        cast(oldbalanceOrg as {{ dbt.type_numeric() }})          as origin_balance_before,
        cast(newbalanceOrig as {{ dbt.type_numeric() }})         as origin_balance_after,

        -- receiving side
        trim(cast(nameDest as {{ dbt.type_string() }}))          as dest_account_id,
        cast(oldbalanceDest as {{ dbt.type_numeric() }})         as dest_balance_before,
        cast(newbalanceDest as {{ dbt.type_numeric() }})         as dest_balance_after,

        -- labels: only 0/1 are mapped; anything else becomes NULL so a
        -- not_null test catches it instead of it silently becoming true
        case cast(isFraud as {{ dbt.type_int() }})
            when 1 then true
            when 0 then false
        end                                                      as is_fraud,

        case cast(isFlaggedFraud as {{ dbt.type_int() }})
            when 1 then true
            when 0 then false
        end                                                      as is_flagged_fraud

    from source

),

with_id as (

    select
        -- PaySim has no ID column. These 9 transaction attributes are unique
        -- together (enforced by tests/assert_stg_transactions_no_duplicate_rows.sql),
        -- so their hash is a stable, unique key. The labels is_fraud and
        -- is_flagged_fraud are deliberately NOT part of the key.
        -- generate_surrogate_key casts each column to text, replaces NULLs with
        -- a placeholder, joins them with '-' and takes the md5.
        -- PORTABILITY NOTE: DuckDB and BigQuery print decimals differently
        -- (9839.640000 vs 9839.64), so the same transaction gets a different ID
        -- on each warehouse. It is unique within each.
        {{ dbt_utils.generate_surrogate_key([
            'step', 'transaction_type', 'amount',
            'origin_account_id', 'origin_balance_before', 'origin_balance_after',
            'dest_account_id', 'dest_balance_before', 'dest_balance_after'
        ]) }} as transaction_id,
        renamed.*
    from renamed

)

select * from with_id
