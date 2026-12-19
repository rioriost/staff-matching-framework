-- Disposable pre-027 PostgreSQL only; the database finishes migrated on success.
-- Set TEST_DATABASE_URL to this same database and pass the files for 027 and 029.
\set ON_ERROR_STOP on
\if :{?audit_chain_migration_file}
\else
DO $$ BEGIN RAISE EXCEPTION 'Pass -v audit_chain_migration_file=PATH to migration 027'; END $$;
\endif
\if :{?audit_digest_migration_file}
\else
DO $$ BEGIN RAISE EXCEPTION 'Pass -v audit_digest_migration_file=PATH to migration 029'; END $$;
\endif
\set fixture_dsn ''
\getenv fixture_dsn TEST_DATABASE_URL
SELECT length(:'fixture_dsn') > 0 AND to_regclass('pii_vault.pii_audit_chain_serializers') IS NULL AS pre_cutover \gset
\if :pre_cutover
\else
DO $$ BEGIN RAISE EXCEPTION 'Use a disposable pre-027 fixture database'; END $$;
\endif
\setenv STAFFMATCH_AUDIT_CHAIN_MIGRATION_FILE :audit_chain_migration_file
\setenv STAFFMATCH_AUDIT_DIGEST_MIGRATION_FILE :audit_digest_migration_file
\set migration_chain_sql `cat -- "$STAFFMATCH_AUDIT_CHAIN_MIGRATION_FILE"`
\set migration_digest_sql `cat -- "$STAFFMATCH_AUDIT_DIGEST_MIGRATION_FILE"`
\setenv STAFFMATCH_AUDIT_CHAIN_MIGRATION_FILE
\setenv STAFFMATCH_AUDIT_DIGEST_MIGRATION_FILE

BEGIN;
CREATE EXTENSION dblink;
CREATE ROLE staffmatch_audit_cutover_owner NOLOGIN NOSUPERUSER NOBYPASSRLS;
CREATE ROLE staffmatch_audit_cutover_caller NOLOGIN NOSUPERUSER NOBYPASSRLS;
GRANT CREATE, USAGE ON SCHEMA pii_vault TO staffmatch_audit_cutover_owner;
ALTER TABLE pii_vault.pii_access_audit_ledger OWNER TO staffmatch_audit_cutover_owner;
ALTER FUNCTION pii_vault.reveal_staff_contact(uuid,uuid,text,uuid) OWNER TO staffmatch_audit_cutover_owner;
GRANT EXECUTE ON FUNCTION pii_vault.reveal_staff_contact(uuid,uuid,text,uuid) TO staffmatch_audit_cutover_caller;

CREATE TEMP TABLE pii_cutover_scopes AS
SELECT md5('audit-cutover-tenant-a')::uuid AS tenant_a,
       md5('audit-cutover-tenant-b')::uuid AS tenant_b,
       md5('audit-cutover-unrelated-tenant')::uuid AS unrelated_tenant;

-- The order of audit IDs and timestamps does not justify a historical append order.
INSERT INTO pii_vault.pii_access_audit_ledger
    (audit_id, tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code,
     client_ip, revealed_at, authorization_id)
SELECT id, tenant, md5('cutover-operator-' || id)::uuid, 'Operator', md5('cutover-staff')::uuid,
       md5('cutover-proposal')::uuid, purpose, ip::inet, event_time, auth_id
FROM pii_cutover_scopes CROSS JOIN LATERAL (VALUES
    (300, tenant_a, 'candidate_offer_call', '192.0.2.10', '2001-02-03 04:05:06.123456+00'::timestamptz,
        md5('cutover-auth')::uuid),
    (301, tenant_b, 'emergency_safety', '2001:db8::2', '2001-02-03 04:05:06.123456+00'::timestamptz, NULL),
    (298, tenant_a, 'contract_issuance', '192.0.2.11', '2001-02-03 04:05:06.123457+00'::timestamptz, NULL)
) AS history(id, tenant, purpose, ip, event_time, auth_id);

CREATE TEMP TABLE pii_audit_before AS
SELECT a.audit_id, to_jsonb(a) AS row_before
FROM pii_vault.pii_access_audit_ledger a WHERE a.audit_id IN (298, 300, 301);
CREATE TEMP TABLE pii_reveal_before AS
SELECT oid, proacl, proowner, prosecdef, proconfig, obj_description(oid, 'pg_proc') AS comment
FROM pg_proc WHERE oid = 'pii_vault.reveal_staff_contact(uuid,uuid,text,uuid)'::regprocedure;
CREATE TEMP TABLE pii_cutover_acl_before AS
SELECT c.relacl, n.nspacl FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.oid = 'pii_vault.pii_access_audit_ledger'::regclass;
CREATE TEMP TABLE pii_cutover_functions_before AS
SELECT oid FROM pg_proc WHERE pronamespace = 'pii_vault'::regnamespace;
CREATE TEMP TABLE pii_cutover_sql AS
SELECT :'migration_chain_sql'::text AS chain, :'migration_digest_sql'::text AS digest;
\unset migration_chain_sql
\unset migration_digest_sql
COMMIT;

SELECT dblink_connect('audit_cutover', :'fixture_dsn');
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM dblink('audit_cutover',
            'SELECT current_database(), system_identifier FROM pg_control_system()') AS r(db name, system_id bigint)
        CROSS JOIN pg_control_system() local_control
        WHERE r.db = current_database() AND r.system_id = local_control.system_identifier
    ) THEN
        RAISE EXCEPTION 'TEST_DATABASE_URL must name this same disposable database';
    END IF;
END;
$$;
SELECT dblink_exec('audit_cutover', 'SET ROLE staffmatch_audit_cutover_owner');
SELECT dblink_exec('audit_cutover', format('SET app.current_tenant_id = %L', unrelated_tenant))
FROM pii_cutover_scopes;

CREATE FUNCTION pg_temp.assert_cutover_owner_cannot_see_history() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM dblink('audit_cutover', $remote$
            SELECT current_user = 'staffmatch_audit_cutover_owner'
                AND row_security_active('pii_vault.pii_access_audit_ledger')
                AND NOT EXISTS (SELECT 1 FROM pii_vault.pii_access_audit_ledger)
        $remote$) AS r(hidden boolean) WHERE r.hidden
    ) THEN
        RAISE EXCEPTION 'Restricted shared owner must not see any test history with the unrelated tenant context';
    END IF;
END;
$$;

SELECT pg_temp.assert_cutover_owner_cannot_see_history();
SELECT dblink_exec('audit_cutover', (SELECT chain FROM pii_cutover_sql));

DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM pii_audit_before b
        LEFT JOIN pii_vault.pii_access_audit_ledger a ON a.audit_id = b.audit_id
        WHERE b.row_before IS DISTINCT FROM
            (to_jsonb(a) - ARRAY['chain_sequence', 'previous_audit_id', 'previous_chain_sequence'])
          OR a.chain_sequence IS NOT NULL OR a.previous_audit_id IS NOT NULL
    ) THEN
        RAISE EXCEPTION '027 changed archived metadata or inferred an order for legacy rows';
    END IF;
END;
$$;

-- Commit a normal positive-sequence row after 027 but before digest backfill.
CREATE FUNCTION pg_temp.cutover_append(id bigint, tenant uuid) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM dblink_exec('audit_cutover', format('SET app.current_tenant_id = %L', tenant));
    PERFORM dblink_exec('audit_cutover', format($insert$
        INSERT INTO pii_vault.pii_access_audit_ledger
            (audit_id, tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code,
             client_ip, revealed_at, authorization_id)
        VALUES (%L, %L, md5('cutover-linked-operator')::uuid, 'Operator', md5('cutover-staff')::uuid,
                md5('cutover-proposal')::uuid, 'candidate_offer_call', '192.0.2.70',
                '2001-02-03 04:05:06.123456+00', md5('cutover-linked-auth')::uuid)
    $insert$, id, tenant));
END;
$$;
SELECT pg_temp.cutover_append(200, tenant_a) FROM pii_cutover_scopes;
CREATE TEMP TABLE pii_linked_before AS
SELECT to_jsonb(a) AS row_before FROM pii_vault.pii_access_audit_ledger a
WHERE a.audit_id = 200 AND a.chain_sequence = 1 AND a.previous_audit_id IS NULL;

SELECT dblink_exec('audit_cutover', format('SET app.current_tenant_id = %L', unrelated_tenant))
FROM pii_cutover_scopes;
SELECT pg_temp.assert_cutover_owner_cannot_see_history();
SELECT dblink_exec('audit_cutover', 'SET TIME ZONE ''Asia/Tokyo''');
SELECT dblink_exec('audit_cutover', (SELECT digest FROM pii_cutover_sql));
SELECT pg_temp.assert_cutover_owner_cannot_see_history();

CREATE TEMP TABLE pii_frozen_archives AS
SELECT s.tenant_id, s.legacy_rows, s.legacy_hash
FROM pii_vault.pii_audit_chain_serializers s, pii_cutover_scopes c
WHERE s.tenant_id IN (c.tenant_a, c.tenant_b);

DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM pii_audit_before b
        LEFT JOIN pii_vault.pii_access_audit_ledger a ON a.audit_id = b.audit_id
        WHERE b.row_before IS DISTINCT FROM (to_jsonb(a) -
            ARRAY['chain_sequence', 'previous_audit_id', 'previous_chain_sequence', 'previous_hash',
                  'entry_hash', 'archive_hash_anchor'])
          OR a.chain_sequence IS NOT NULL OR a.previous_audit_id IS NOT NULL
          OR a.previous_hash IS NOT NULL OR a.entry_hash IS NOT NULL OR a.archive_hash_anchor IS NOT NULL
    ) THEN
        RAISE EXCEPTION '029 changed archived metadata or assigned per-row legacy digests or links';
    END IF;
    -- Independent SHA-256 vectors use network-order integers, PostgreSQL's
    -- 2000-01-01 epoch, binary inet, and tagged optional UUIDs.
    IF NOT EXISTS (
        SELECT 1 FROM pii_frozen_archives a, pii_frozen_archives b, pii_cutover_scopes c
        WHERE a.tenant_id = c.tenant_a AND b.tenant_id = c.tenant_b
          AND a.legacy_rows = 2 AND b.legacy_rows = 1
          AND a.legacy_hash = decode('0006521976b2789d0a15c7dfcbc09141099467d3305f08b1eb22a3bcc776a5b5', 'hex')
          AND b.legacy_hash = decode('da0187f51a13dfe9c9bb270833fcdfc83d6b3082e0d72c9fedf210838bd16ce7', 'hex')
    ) THEN
        RAISE EXCEPTION '029 failed to freeze both scoped legacy archives, including the legacy-only tenant';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pii_linked_before b, pii_vault.pii_access_audit_ledger a, pii_frozen_archives s
        WHERE a.audit_id = 200 AND s.tenant_id = a.tenant_id
          AND b.row_before = (to_jsonb(a) - ARRAY['previous_hash', 'entry_hash', 'archive_hash_anchor'])
          AND a.previous_hash = s.legacy_hash AND a.archive_hash_anchor = s.legacy_hash
          AND a.entry_hash = decode('db919b38ae1bb08cb4cf4fc229afcb01dde01c6e244e5fdd0f0814298d29056b', 'hex')
    ) THEN
        RAISE EXCEPTION '029 did not preserve and bind the already-linked row to its archived legacy prefix';
    END IF;
END;
$$;

-- The pre-029 row's new digest must be usable by an append without a timezone convention.
SELECT dblink_exec('audit_cutover', 'SET TIME ZONE ''UTC''');
SELECT pg_temp.cutover_append(199, tenant_a) FROM pii_cutover_scopes;
SELECT pg_temp.cutover_append(201, tenant_b) FROM pii_cutover_scopes;

DO $$
BEGIN
    PERFORM set_config('TimeZone', 'America/Los_Angeles', true);
    IF NOT EXISTS (
        SELECT 1 FROM pii_vault.pii_access_audit_ledger p
        JOIN pii_vault.pii_access_audit_ledger a ON a.tenant_id = p.tenant_id
        WHERE p.audit_id = 200 AND a.audit_id = 199 AND a.chain_sequence = 2
          AND a.previous_audit_id = p.audit_id AND a.previous_hash = p.entry_hash
          AND a.archive_hash_anchor IS NULL
          AND p.entry_hash = pii_vault.audit_link_hash(p)
          AND octet_length(a.entry_hash) = 32 AND a.entry_hash <> p.entry_hash
    ) OR NOT EXISTS (
        SELECT 1 FROM pii_vault.pii_access_audit_ledger a
        JOIN pii_frozen_archives s ON s.tenant_id = a.tenant_id
        WHERE a.audit_id = 201 AND a.chain_sequence = 1 AND a.previous_audit_id IS NULL
          AND a.previous_hash = s.legacy_hash AND a.archive_hash_anchor = s.legacy_hash
          AND octet_length(a.entry_hash) = 32
    ) THEN
        RAISE EXCEPTION 'Fresh appends did not extend their own backfilled row or frozen archive';
    END IF;
END;
$$;

SELECT dblink_exec('audit_cutover', format('SET app.current_tenant_id = %L', tenant_a))
FROM pii_cutover_scopes;
SELECT n AS visible_archive FROM dblink('audit_cutover',
    'SELECT count(*) FROM pii_vault.pii_access_audit_ledger WHERE audit_id = 300')
    AS visible(n bigint) \gset
SELECT :'visible_archive'::bigint = 1 AS can_probe_archive \gset
\if :can_probe_archive
\else
DO $$ BEGIN RAISE EXCEPTION 'Archive mutation probes must see their own legacy row under FORCE RLS'; END $$;
\endif

DO $$
DECLARE
    statement text;
BEGIN
    FOREACH statement IN ARRAY ARRAY[
        'UPDATE pii_vault.pii_access_audit_ledger SET authorization_id = NULL WHERE audit_id = 300',
        'DELETE FROM pii_vault.pii_access_audit_ledger WHERE audit_id = 300',
        'TRUNCATE pii_vault.pii_access_audit_ledger',
        'UPDATE pii_vault.pii_audit_chain_serializers SET legacy_rows = 0
            WHERE tenant_id = current_setting(''app.current_tenant_id'')::uuid',
        'UPDATE pii_vault.pii_audit_chain_serializers SET legacy_hash = decode(repeat(''00'', 32), ''hex'')
            WHERE tenant_id = current_setting(''app.current_tenant_id'')::uuid',
        'DELETE FROM pii_vault.pii_audit_chain_serializers
            WHERE tenant_id = current_setting(''app.current_tenant_id'')::uuid',
        'TRUNCATE pii_vault.pii_audit_chain_serializers, pii_vault.pii_access_audit_ledger'
    ] LOOP
        BEGIN
            PERFORM dblink_exec('audit_cutover', statement);
            RAISE EXCEPTION 'Legacy row accepted an ordinary mutation: %', statement;
        EXCEPTION WHEN check_violation THEN
            NULL;
        END;
    END LOOP;
    IF EXISTS (
        SELECT 1 FROM pii_frozen_archives f
        LEFT JOIN pii_vault.pii_audit_chain_serializers s USING (tenant_id)
        WHERE (s.legacy_rows, s.legacy_hash) IS DISTINCT FROM (f.legacy_rows, f.legacy_hash)
    ) THEN
        RAISE EXCEPTION 'Normal appends or rejected edits changed the frozen legacy archives';
    END IF;
END;
$$;

SELECT dblink_disconnect('audit_cutover');

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pii_reveal_before b JOIN pg_proc p ON b.oid = p.oid
        WHERE p.oid = 'pii_vault.reveal_staff_contact(uuid,uuid,text,uuid)'::regprocedure
          AND b.proacl IS NOT DISTINCT FROM p.proacl AND b.proowner = p.proowner
          AND b.prosecdef = p.prosecdef AND b.proconfig = p.proconfig
          AND b.comment = obj_description(p.oid, 'pg_proc')
    ) OR NOT EXISTS (
        SELECT 1 FROM pii_cutover_acl_before b, pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.oid = 'pii_vault.pii_access_audit_ledger'::regclass
          AND c.relrowsecurity AND c.relforcerowsecurity
          AND b.relacl IS NOT DISTINCT FROM c.relacl AND b.nspacl IS NOT DISTINCT FROM n.nspacl
    ) OR NOT EXISTS (
        SELECT 1 FROM pg_class WHERE oid = 'pii_vault.pii_audit_chain_serializers'::regclass
          AND relrowsecurity AND relforcerowsecurity
    ) OR EXISTS (
        SELECT 1 FROM pg_proc p
        WHERE p.pronamespace = 'pii_vault'::regnamespace
          AND NOT EXISTS (SELECT 1 FROM pii_cutover_functions_before b WHERE b.oid = p.oid)
          AND has_function_privilege('staffmatch_audit_cutover_caller', p.oid, 'EXECUTE')
    ) OR has_any_column_privilege('staffmatch_audit_cutover_caller',
        'pii_vault.pii_access_audit_ledger', 'SELECT')
      OR has_any_column_privilege('staffmatch_audit_cutover_caller',
        'pii_vault.pii_audit_chain_serializers', 'SELECT')
      OR has_any_column_privilege('staffmatch_audit_cutover_caller',
        'pii_vault.staff_pii_identities', 'SELECT') THEN
        RAISE EXCEPTION 'Cutover changed existing privileges or exposed private audit/decode data';
    END IF;
END;
$$;

\echo [PASS] 027/029 preserve hidden FORCE RLS archives, backfill linked digests, and preserve the reveal boundary.
