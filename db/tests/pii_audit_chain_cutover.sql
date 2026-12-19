-- Disposable pre-027 PostgreSQL only; the database finishes migrated on success.
-- Set TEST_DATABASE_URL for this same database and pass -v audit_chain_migration_file=PATH.
\set ON_ERROR_STOP on
\if :{?audit_chain_migration_file}
\else
DO $$ BEGIN RAISE EXCEPTION 'Pass -v audit_chain_migration_file=PATH to migration 027'; END $$;
\endif
\set fixture_dsn ''
\getenv fixture_dsn TEST_DATABASE_URL
SELECT length(:'fixture_dsn') > 0 AND to_regclass('pii_vault.pii_audit_chain_serializers') IS NULL AS pre_cutover \gset
\if :pre_cutover
\else
DO $$ BEGIN RAISE EXCEPTION 'Use a disposable pre-027 fixture database'; END $$;
\endif
\setenv STAFFMATCH_AUDIT_CHAIN_MIGRATION_FILE :audit_chain_migration_file
\set migration_sql `cat -- "$STAFFMATCH_AUDIT_CHAIN_MIGRATION_FILE"`
\setenv STAFFMATCH_AUDIT_CHAIN_MIGRATION_FILE

BEGIN;
CREATE EXTENSION dblink;
CREATE ROLE staffmatch_audit_cutover_owner NOLOGIN NOSUPERUSER NOBYPASSRLS;
CREATE ROLE staffmatch_audit_cutover_caller NOLOGIN NOSUPERUSER NOBYPASSRLS;
GRANT CREATE, USAGE ON SCHEMA pii_vault TO staffmatch_audit_cutover_owner;
ALTER TABLE pii_vault.pii_access_audit_ledger OWNER TO staffmatch_audit_cutover_owner;
ALTER FUNCTION pii_vault.reveal_staff_contact(uuid,uuid,text,uuid) OWNER TO staffmatch_audit_cutover_owner;
GRANT EXECUTE ON FUNCTION pii_vault.reveal_staff_contact(uuid,uuid,text,uuid) TO staffmatch_audit_cutover_caller;

INSERT INTO pii_vault.pii_access_audit_ledger
    (audit_id, tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code, authorization_id)
VALUES (
    300, 'ca110000-0000-0000-0000-000000000001', 'ca110000-0000-0000-0000-000000000002',
    'Operator', 'ca110000-0000-0000-0000-000000000003', 'ca110000-0000-0000-0000-000000000004',
    'candidate_offer_call', 'ca110000-0000-0000-0000-000000000005'
);
CREATE TEMP TABLE pii_audit_before AS
SELECT to_jsonb(a) AS row_before FROM pii_vault.pii_access_audit_ledger a WHERE a.audit_id = 300;
CREATE TEMP TABLE pii_reveal_before AS
SELECT oid, proacl, proowner, prosecdef, proconfig, obj_description(oid, 'pg_proc') AS comment
FROM pg_proc WHERE oid = 'pii_vault.reveal_staff_contact(uuid,uuid,text,uuid)'::regprocedure;
CREATE TEMP TABLE pii_cutover_sql AS SELECT :'migration_sql'::text AS migration;
\unset migration_sql
COMMIT;

SELECT dblink_connect('audit_cutover', :'fixture_dsn');
SELECT dblink_exec('audit_cutover', 'SET ROLE staffmatch_audit_cutover_owner');
SELECT dblink_exec('audit_cutover', $$SET app.current_tenant_id = 'ca110000-0000-0000-0000-000000000099'$$);

DO $$
DECLARE
    visible bigint;
BEGIN
    SELECT n INTO STRICT visible FROM dblink('audit_cutover', 'SELECT count(*) FROM pii_vault.pii_access_audit_ledger')
        AS r(n bigint);
    IF visible <> 0 THEN
        RAISE EXCEPTION 'Fixture owner should see no legacy rows under FORCE RLS';
    END IF;
    BEGIN
        PERFORM dblink_exec('audit_cutover', (SELECT migration FROM pii_cutover_sql));
        RAISE EXCEPTION 'Migration ran despite legacy history hidden by RLS';
    EXCEPTION WHEN SQLSTATE '55000' THEN
        IF SQLERRM <> 'PII_AUDIT_CHAIN_CUTOVER: existing audit rows have no verified tenant-local order' THEN
            RAISE;
        END IF;
    END;
    PERFORM dblink_exec('audit_cutover', 'ROLLBACK');
    IF (SELECT row_before FROM pii_audit_before) IS DISTINCT FROM
        (SELECT to_jsonb(a) FROM pii_vault.pii_access_audit_ledger a WHERE a.audit_id = 300)
        OR to_regclass('pii_vault.pii_audit_chain_serializers') IS NOT NULL THEN
        RAISE EXCEPTION 'Refusing cutover changed history, attribution, or schema';
    END IF;
END;
$$;

-- Remove only the synthetic probe, then test the supported empty cutover under the same restricted owner.
DELETE FROM pii_vault.pii_access_audit_ledger WHERE audit_id = 300;
SELECT dblink_exec('audit_cutover', (SELECT migration FROM pii_cutover_sql));
SELECT dblink_disconnect('audit_cutover');

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pii_reveal_before b JOIN pg_proc p ON b.oid = p.oid
        WHERE p.oid = 'pii_vault.reveal_staff_contact(uuid,uuid,text,uuid)'::regprocedure
          AND b.proacl IS NOT DISTINCT FROM p.proacl AND b.proowner = p.proowner
          AND b.prosecdef = p.prosecdef AND b.proconfig = p.proconfig
          AND b.comment = obj_description(p.oid, 'pg_proc')
    ) OR to_regclass('pii_vault.pii_audit_chain_serializers') IS NULL THEN
        RAISE EXCEPTION 'Empty cutover changed the existing fixture RPC identity or privilege boundary';
    END IF;
END;
$$;

\echo [PASS] Migration 027 rejects nonempty FORCE RLS history and preserves existing RPC privileges on empty cutover.
