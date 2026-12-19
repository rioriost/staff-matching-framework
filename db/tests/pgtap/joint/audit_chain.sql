\set ON_ERROR_STOP on
\if :{?audit_chain_cases_file}
\else
DO $$ BEGIN RAISE EXCEPTION 'Pass -v audit_chain_cases_file=PATH for the generated Lean audit chain JSON'; END $$;
\endif
\setenv STAFFMATCH_AUDIT_CHAIN_CASES_FILE :audit_chain_cases_file
\set audit_chain_oracle `jq -cse 'if length == 1 then .[0] else error("expected one JSON document") end' -- "$STAFFMATCH_AUDIT_CHAIN_CASES_FILE"`
\setenv STAFFMATCH_AUDIT_CHAIN_CASES_FILE

BEGIN;
SELECT plan(25);

CREATE TEMP TABLE audit_manifest AS SELECT :'audit_chain_oracle'::jsonb AS doc;
\unset audit_chain_oracle
SELECT ok(doc -> 'schema_version' = '1'::jsonb
          AND jsonb_array_length(doc -> 'append_steps') = 6,
          'The Lean artifact has six model appends') FROM audit_manifest;

-- Only the model's sequence and predecessor identities are compared. A SQL
-- audit ID is not a digest and the SQL ledger does not implement digest checks.
CREATE TEMP TABLE audit_cases AS
SELECT step.*, md5('audit-chain-tenant:' || tenant)::uuid AS tenant_id,
       md5('audit-chain-actor:' || source)::uuid AS actor_id,
       md5('audit-chain-staff:' || tenant)::uuid AS staff_id,
       md5('audit-chain-order:' || tenant)::uuid AS order_id,
       md5('audit-chain-branch:' || tenant)::uuid AS branch_id,
       md5('audit-chain-proposal:' || tenant)::uuid AS proposal_id,
       md5('audit-chain-authorization:' || tenant)::uuid AS authorization_id
FROM audit_manifest CROSS JOIN LATERAL jsonb_to_recordset(doc -> 'append_steps')
    AS step(source integer, tenant text, sequence bigint, previous_source integer, snapshots jsonb);

CREATE TEMP VIEW audit_scopes AS
SELECT DISTINCT tenant, tenant_id, staff_id, order_id, branch_id, proposal_id, authorization_id FROM audit_cases;
INSERT INTO saas_control.tenants
    (tenant_id, tenant_slug, company_legal_name, dispatch_license_no, license_valid_until, plan_tier, status)
SELECT tenant_id, 'audit-chain-' || tenant, 'Synthetic tenant', 'TAP-AUDIT', current_date + 365, 'standard', 'active'
FROM audit_scopes;
INSERT INTO saas_control.tenant_placements
    (tenant_id, isolation_mode, horizondb_writer_host, horizondb_reader_host, horizondb_database_name,
     blob_account_url, blob_container_prefix, servicebus_namespace, keyvault_key_uri, entra_uami_client_id)
SELECT tenant_id, 'shared_rls', 'writer.invalid', 'reader.invalid', 'audit_chain',
       'https://blob.invalid', 'tap', 'bus.invalid', 'https://key.invalid', tenant_id
FROM audit_scopes;
INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids)
SELECT tenant_id, actor_id, actor_id, 'tenant_operator', ARRAY[branch_id] FROM audit_cases;
INSERT INTO matching_core.staff_profiles
    (tenant_id, staff_id, branch_id, display_code, masked_name, nearest_station_cd, desired_min_wage)
SELECT tenant_id, staff_id, branch_id, 'TAP-AUDIT', 'Masked fixture', 'ST-TOKYO', 1500 FROM audit_scopes;
INSERT INTO matching_core.job_orders
    (tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title, work_station_cd, occupation_cd,
     min_pay_rate, max_pay_rate, bill_rate, start_date, end_date, contract_days)
SELECT tenant_id, order_id, branch_id, order_id, order_id, 'TAP-AUDIT', 'Fixture job',
       'ST-TOKYO', 'ISCO-2512', 1500, 1600, 2000, current_date, current_date + 31, 32
FROM audit_scopes;
INSERT INTO pii_vault.staff_pii_identities
    (tenant_id, staff_id, branch_id, legal_name_cipher, kana_name_cipher, birth_date_cipher,
     full_address_cipher, phone_cipher, email_cipher)
SELECT tenant_id, staff_id, branch_id, convert_to('Synthetic no PII', 'UTF8'), '\x', '\x', '\x',
       convert_to('555-0100', 'UTF8'), convert_to('fixture@example.invalid', 'UTF8')
FROM audit_scopes;
INSERT INTO matching_core.match_proposals
    (tenant_id, proposal_id, order_id, staff_id, base_score_bp, final_score_bp)
SELECT tenant_id, proposal_id, order_id, staff_id, 8000, 8500 FROM audit_scopes;
INSERT INTO pii_vault.staff_reveal_authorizations
    (tenant_id, authorization_id, staff_id, proposal_id, purpose_code, kind, expires_at)
SELECT tenant_id, authorization_id, staff_id, proposal_id, 'candidate_offer_call', 'candidate_consent',
       clock_timestamp() + interval '1 hour' FROM audit_scopes;

CREATE ROLE staffmatch_pgtap_audit_runtime NOLOGIN NOSUPERUSER NOBYPASSRLS;
\set runtime_role staffmatch_pgtap_audit_runtime
\ir ../../../grants/production_runtime.sql
SELECT ok(NOT has_schema_privilege('staffmatch_pgtap_audit_runtime', 'pii_vault', 'USAGE, CREATE')
          AND NOT has_function_privilege('staffmatch_pgtap_audit_runtime',
              'pii_vault.reveal_staff_contact(uuid,uuid,text,uuid)', 'EXECUTE')
          AND NOT has_function_privilege('staffmatch_pgtap_audit_runtime',
              'pii_vault.assign_pii_audit_chain_link()', 'EXECUTE')
          AND NOT has_table_privilege('staffmatch_pgtap_audit_runtime',
              'pii_vault.staff_pii_identities', 'SELECT')
          AND NOT has_table_privilege('staffmatch_pgtap_audit_runtime',
              'pii_vault.pii_access_audit_ledger', 'SELECT,INSERT')
          AND NOT has_table_privilege('staffmatch_pgtap_audit_runtime',
              'pii_vault.pii_audit_chain_serializers', 'SELECT,INSERT,UPDATE'),
          'Runtime cannot use the vault, execute reveal, or access the ledger or serializer');

CREATE ROLE staffmatch_pgtap_audit_reveal NOLOGIN NOSUPERUSER NOBYPASSRLS;
GRANT USAGE ON SCHEMA pii_vault TO staffmatch_pgtap_audit_reveal;
SELECT ok(NOT has_function_privilege('staffmatch_pgtap_audit_reveal',
              'pii_vault.reveal_staff_contact(uuid,uuid,text,uuid)', 'EXECUTE')
          AND NOT has_table_privilege('staffmatch_pgtap_audit_reveal',
              'pii_vault.staff_pii_identities', 'SELECT')
          AND NOT has_table_privilege('staffmatch_pgtap_audit_reveal',
              'pii_vault.pii_audit_chain_serializers', 'SELECT,INSERT,UPDATE'),
          'Isolated fixture starts without reveal EXECUTE, PII reads or chain-state access');
GRANT EXECUTE ON FUNCTION pii_vault.reveal_staff_contact(uuid,uuid,text,uuid)
    TO staffmatch_pgtap_audit_reveal;

CREATE FUNCTION pg_temp.probe_pii_audit_append(step integer) RETURNS SETOF text LANGUAGE plpgsql AS $$
DECLARE
    c audit_cases%ROWTYPE;
    contact record;
    prior_id bigint;
    actual jsonb;
    expected jsonb;
BEGIN
    SELECT * INTO STRICT c FROM audit_cases WHERE source = step;
    PERFORM set_config('app.current_tenant_id', c.tenant_id::text, true);
    PERFORM set_config('app.user_id', c.actor_id::text, true);
    PERFORM set_config('app.current_role', 'Operator', true);
    PERFORM set_config('app.branch_id', c.branch_id::text, true);
    SET LOCAL ROLE staffmatch_pgtap_audit_reveal;
    SELECT r.staff_id, r.remaining_15m_quota INTO STRICT contact
    FROM pii_vault.reveal_staff_contact(c.staff_id, c.proposal_id, 'candidate_offer_call') r;
    RESET ROLE;
    RETURN NEXT is(jsonb_build_array(contact.staff_id, contact.remaining_15m_quota),
        jsonb_build_array(c.staff_id, 14), format('step %s: fixture reveal and quota', step));

    IF c.previous_source IS NOT NULL THEN
        SELECT a.audit_id INTO STRICT prior_id
        FROM pii_vault.pii_access_audit_ledger a JOIN audit_cases p ON a.operator_id = p.actor_id
        WHERE p.source = c.previous_source AND a.tenant_id = c.tenant_id;
    END IF;
    SELECT jsonb_agg(jsonb_build_array(a.chain_sequence, a.previous_audit_id, a.tenant_id, a.staff_id,
        a.operator_role, a.proposal_id, a.purpose_code, a.authorization_id)) INTO actual
    FROM pii_vault.pii_access_audit_ledger a WHERE a.operator_id = c.actor_id;
    expected := jsonb_build_array(jsonb_build_array(c.sequence, prior_id, c.tenant_id, c.staff_id,
        'Operator', c.proposal_id, 'candidate_offer_call', c.authorization_id));
    RETURN NEXT is(actual, expected, format('step %s: sequence, predecessor and original attribution', step));

    SELECT jsonb_object_agg(scope.tenant, COALESCE((
        SELECT jsonb_agg(a.operator_id ORDER BY a.chain_sequence)
        FROM pii_vault.pii_access_audit_ledger a
        WHERE a.tenant_id = md5('audit-chain-tenant:' || scope.tenant)::uuid
    ), '[]')) INTO actual
    FROM jsonb_to_recordset(c.snapshots) AS scope(tenant text);
    SELECT jsonb_object_agg(scope.tenant, COALESCE((
        SELECT jsonb_agg(prior.actor_id ORDER BY ids.ordinal)
        FROM unnest(scope.sources) WITH ORDINALITY AS ids(source, ordinal)
        JOIN audit_cases prior USING (source)
    ), '[]')) INTO expected
    FROM jsonb_to_recordset(c.snapshots) AS scope(tenant text, sources integer[]);
    RETURN NEXT is(actual, expected, format('step %s: isolated tenant snapshots', step));
END;
$$;

SELECT pg_temp.probe_pii_audit_append(source) FROM audit_cases ORDER BY source;

SELECT throws_ok(
    $$INSERT INTO pii_vault.pii_access_audit_ledger
        (tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code, chain_sequence)
      SELECT tenant_id, actor_id, 'Operator', staff_id, proposal_id, 'candidate_offer_call', 1 FROM audit_cases
      WHERE source = 0$$,
    '23514', 'PII audit chain links are assigned by the ledger', 'A caller cannot assign a sequence directly');
SELECT throws_ok(
    $$UPDATE pii_vault.pii_access_audit_ledger SET audit_id = -1 WHERE operator_id =
        (SELECT actor_id FROM audit_cases WHERE source = 5)$$,
    '23514', 'PII audit record identifiers and chain links cannot change', 'An existing audit identity cannot change');
SELECT throws_ok(
    $$DELETE FROM pii_vault.pii_access_audit_ledger WHERE operator_id =
        (SELECT actor_id FROM audit_cases WHERE source = 0)$$,
    '23503', NULL, 'Privileged fixture cleanup cannot delete a predecessor with a surviving successor');

INSERT INTO pii_vault.pii_access_audit_ledger
    (audit_id, tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code)
SELECT audit_id, tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code
FROM pii_vault.pii_access_audit_ledger WHERE operator_id = (SELECT actor_id FROM audit_cases WHERE source = 4)
ON CONFLICT (audit_id) DO NOTHING;

INSERT INTO pii_vault.pii_access_audit_ledger
    (audit_id, tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code)
SELECT id, tenant_id, actor_id, 'Operator', staff_id, proposal_id, 'candidate_offer_call'
FROM audit_cases CROSS JOIN (VALUES (-1), (-2)) AS identifiers(id)
WHERE source = 4 ORDER BY id DESC;

SELECT is(
    (SELECT jsonb_agg(jsonb_build_array(chain_sequence, audit_id, previous_audit_id) ORDER BY chain_sequence)
     FROM pii_vault.pii_access_audit_ledger WHERE audit_id IN (-1, -2)),
    (SELECT jsonb_build_array(jsonb_build_array(4, -1, audit_id), jsonb_build_array(5, -2, -1))
     FROM pii_vault.pii_access_audit_ledger
     WHERE operator_id = (SELECT actor_id FROM audit_cases WHERE source = 4) AND audit_id NOT IN (-1, -2)),
    'Skipped inserts do not consume a position, and ID ordering is irrelevant for multi-row appends');

SELECT * FROM finish();
ROLLBACK;
