-- Operator step for PostgreSQL 17: after schema migrations and before creating
-- a tenant-filtered Stamp publication. Run on its publisher as the table owner
-- (or superuser): psql -X -d <publisher> -f db/grants/stamp_replication_identity.sql
-- Use autocommit; do not use --single-transaction or run inside BEGIN/COMMIT.
-- Each index builds concurrently; each final ALTER TABLE needs a brief table lock.
-- Do not run alongside other schema changes or another copy of this script.
--
-- Reruns reuse valid indexes with the exact intended definition and skip identities
-- already set. An error stops the script; previous successful changes remain.
-- An invalid index left by a failed build, or any other name collision, stops
-- preflight before persistent changes. Inspect it and resolve the collision
-- manually. For a confirmed standalone invalid index left by this build, use
-- DROP INDEX CONCURRENTLY <schema>.<index> outside a transaction, then rerun.
\set ON_ERROR_STOP on
-- Make pg_get_indexdef output independent of the session defaults.
SET search_path = pg_catalog, pg_temp;
SET quote_all_identifiers = off;

CREATE TEMP VIEW stamp_replica_identity_targets AS
WITH targets(schema_name, table_name, old_key) AS (
    VALUES
        ('contract_finance', 'reconciliation_quarantine', 'quarantine_id'),
        ('matching_core', 'durable_workflow_instances', 'workflow_instance_id'),
        ('pii_vault', 'pii_access_audit_ledger', 'audit_id'),
        ('public', 'job_orders', 'job_id'),
        ('public', 'matching_evaluations', 'evaluation_id'),
        ('public', 'pii_audit_ledger', 'entry_id'),
        ('public', 'pii_jit_tickets', 'ticket_id'),
        ('public', 'placement_contracts', 'contract_id'),
        ('public', 'staff_pii_vault', 'staff_id'),
        ('public', 'staff_profiles', 'staff_id')
), expected AS (
    SELECT targets.*,
           format('%I.%I', schema_name, table_name) AS qualified_table,
           table_name || '_tenant_replica_identity_idx' AS index_name,
           format('tenant_id, %I', old_key) AS key_columns
    FROM targets
)
SELECT e.*,
       i.index_oid,
       EXISTS (
           SELECT FROM pg_attribute tenant
           JOIN pg_attribute old ON old.attrelid = tenant.attrelid
           JOIN pg_index pk ON pk.indrelid = old.attrelid
               AND pk.indisprimary AND pk.indisvalid
               AND pk.indnkeyatts = 1 AND pk.indkey[0] = old.attnum
           WHERE tenant.attrelid = t.oid
               AND t.relkind = 'r' AND t.relpersistence = 'p'
               AND tenant.attname = 'tenant_id' AND tenant.attnum > 0
               AND tenant.attnotnull AND NOT tenant.attisdropped
               AND old.attname = e.old_key AND old.attnum > 0
               AND old.attnotnull AND NOT old.attisdropped
       ) AS table_matches,
       coalesce(idx.indisvalid AND idx.indisready AND idx.indislive
           AND idx.indimmediate AND idx.indrelid = t.oid
           AND pg_get_indexdef(idx.indexrelid) = format(
               'CREATE UNIQUE INDEX %I ON %s USING btree (%s)',
               e.index_name, e.qualified_table, e.key_columns
           ), false) AS index_matches,
       coalesce(t.relreplident = 'i' AND idx.indisreplident, false) AS installed
FROM expected e
CROSS JOIN LATERAL (
    SELECT to_regclass(format('%I.%I', e.schema_name, e.index_name)) AS index_oid
) i
LEFT JOIN pg_class t ON t.oid = to_regclass(e.qualified_table)
LEFT JOIN pg_index idx ON idx.indexrelid = i.index_oid;

DO $$
DECLARE
    target record;
BEGIN
    FOR target IN SELECT * FROM pg_temp.stamp_replica_identity_targets ORDER BY qualified_table LOOP
        IF NOT target.table_matches THEN
            RAISE EXCEPTION 'Expected permanent table % with NOT NULL tenant_id and primary key (%)',
                target.qualified_table, target.old_key;
        END IF;
        IF target.index_oid IS NOT NULL AND NOT target.index_matches THEN
            RAISE EXCEPTION 'Index %.% is invalid or does not match the expected definition',
                target.schema_name, target.index_name;
        END IF;
    END LOOP;
END;
$$;

SELECT format('CREATE UNIQUE INDEX CONCURRENTLY %I ON %s USING btree (%s)',
              index_name, qualified_table, key_columns)
FROM pg_temp.stamp_replica_identity_targets
WHERE index_oid IS NULL
ORDER BY qualified_table
\gexec

SELECT format('ALTER TABLE %s REPLICA IDENTITY USING INDEX %I', qualified_table, index_name)
FROM pg_temp.stamp_replica_identity_targets
WHERE table_matches AND index_matches AND NOT installed
ORDER BY qualified_table
\gexec

DO $$
DECLARE
    missing text;
BEGIN
    SELECT string_agg(qualified_table, ', ' ORDER BY qualified_table) INTO missing
    FROM pg_temp.stamp_replica_identity_targets
    WHERE NOT (table_matches AND index_matches AND installed);
    IF missing IS NOT NULL THEN
        RAISE EXCEPTION 'Replica identity setup incomplete for %', missing;
    END IF;
END;
$$;
