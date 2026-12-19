\set ON_ERROR_STOP on
\if :{?pii_authorization_cases_file}
\else
DO $$ BEGIN RAISE EXCEPTION 'Pass -v pii_authorization_cases_file=PATH for the generated Lean PII authorization JSON'; END $$;
\endif
\setenv STAFFMATCH_PII_AUTHORIZATION_CASES_FILE :pii_authorization_cases_file
\set pii_auth_oracle `jq -cse 'if length == 1 then .[0] else error("expected one JSON document") end' -- "$STAFFMATCH_PII_AUTHORIZATION_CASES_FILE"`
\setenv STAFFMATCH_PII_AUTHORIZATION_CASES_FILE

BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT plan(150);

CREATE TEMP TABLE pii_auth_manifest AS SELECT :'pii_auth_oracle'::jsonb AS doc;
\unset pii_auth_oracle
SELECT ok(
    doc -> 'schema_version' = '1'::jsonb AND doc -> 'case_count' = '72'::jsonb
    AND jsonb_array_length(doc -> 'cases') = 72,
    'PII authorization oracle has schema version 1 and exactly 72 cases'
)
FROM pii_auth_manifest;

CREATE TEMP TABLE pii_auth_inputs AS
SELECT c.*
FROM pii_auth_manifest
CROSS JOIN LATERAL jsonb_to_recordset(doc -> 'cases') AS c(
    case_id integer, label text, request jsonb, context jsonb, membership jsonb, authorizations jsonb,
    expected_result text, expected_authorization_id integer
);
SELECT results_eq(
    $$SELECT case_id FROM pii_auth_inputs ORDER BY case_id$$,
    $$SELECT generate_series(1, 72)$$,
    'PII authorization case IDs are unique and contiguous'
);
SELECT is(count(*), 0::bigint, 'Every case has typed fixture input and an explicit disposition')
FROM pii_auth_inputs
WHERE (
    label ~ '^[a-z][a-z_-]+$' AND jsonb_typeof(request) = 'object' AND jsonb_typeof(context) = 'object'
    AND (membership IS NULL OR jsonb_typeof(membership) = 'object') AND jsonb_typeof(authorizations) = 'array'
    AND expected_result IN ('allowed', 'incomplete_principal', 'unsupported_purpose',
                            'context_mismatch', 'no_current_authorization')
    AND (expected_authorization_id IS NOT NULL) = (expected_result = 'allowed')
) IS NOT TRUE;
SELECT is(count(DISTINCT label), 72::bigint, 'Every PII authorization boundary has a distinct label')
FROM pii_auth_inputs;

-- Case-local namespaces prevent one case from supplying membership, authorization or quota to another.
-- The order-preserving UUID encoding also preserves the Lean model's authorization ID tiebreaker.
CREATE FUNCTION pg_temp.pii_auth_id(case_id integer, logical_id integer)
RETURNS uuid LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT ('abc10000-0000-0000-' || lpad(to_hex(case_id), 4, '0') || '-' ||
            lpad(to_hex(logical_id), 12, '0'))::uuid;
$$;

CREATE TEMP TABLE pii_auth_cases AS
SELECT i.case_id, i.label, i.authorizations, i.expected_result,
       pg_temp.pii_auth_id(i.case_id, i.expected_authorization_id) AS expected_authorization_id,
       pg_temp.pii_auth_id(i.case_id, r.tenant_id) AS request_tenant,
       pg_temp.pii_auth_id(i.case_id, r.actor_id) AS request_actor,
       r.role_claim, pg_temp.pii_auth_id(i.case_id, r.branch_id) AS request_branch,
       pg_temp.pii_auth_id(i.case_id, r.staff_id) AS request_staff,
       pg_temp.pii_auth_id(i.case_id, r.proposal_id) AS request_proposal,
       r.purpose_code, pg_temp.pii_auth_id(i.case_id, r.jit_approval_id) AS request_jit,
       pg_temp.pii_auth_id(i.case_id, c.tenant_id) AS context_tenant,
       pg_temp.pii_auth_id(i.case_id, c.proposal_id) AS proposal_id,
       pg_temp.pii_auth_id(i.case_id, c.staff_id) AS staff_id, c.status,
       pg_temp.pii_auth_id(i.case_id, 60) AS order_id,
       pg_temp.pii_auth_id(i.case_id, c.staff_branch) AS staff_branch,
       pg_temp.pii_auth_id(i.case_id, c.order_branch) AS order_branch,
       pg_temp.pii_auth_id(i.case_id, c.identity_branch) AS identity_branch,
       c.active_tenant, c.shared_placement,
       pg_temp.pii_auth_id(i.case_id, m.tenant_id) AS member_tenant,
       pg_temp.pii_auth_id(i.case_id, m.user_id) AS member_actor, m.role_code, m.active,
       ARRAY(SELECT pg_temp.pii_auth_id(i.case_id, b.branch) FROM unnest(m.assigned_branches) AS b(branch))
           AS assigned_branches
FROM pii_auth_inputs i
CROSS JOIN LATERAL jsonb_to_record(i.request) AS r(
    tenant_id integer, actor_id integer, role_claim text, branch_id integer, staff_id integer,
    proposal_id integer, purpose_code text, jit_approval_id integer
)
CROSS JOIN LATERAL jsonb_to_record(i.context) AS c(
    tenant_id integer, proposal_id integer, staff_id integer, status text, staff_branch integer,
    order_branch integer, identity_branch integer, active_tenant boolean, shared_placement boolean
)
LEFT JOIN LATERAL jsonb_to_record(i.membership) AS m(
    tenant_id integer, user_id integer, role_code text, active boolean, assigned_branches integer[]
) ON true;

CREATE TEMP TABLE pii_auth_tenants AS
SELECT c.case_id, t.tenant_id,
       CASE WHEN t.tenant_id = c.context_tenant AND NOT c.active_tenant THEN 'suspended' ELSE 'active' END AS status,
       CASE WHEN t.tenant_id = c.context_tenant AND NOT c.shared_placement
            THEN 'deployment_stamp' ELSE 'shared_rls' END AS isolation_mode
FROM pii_auth_cases c
CROSS JOIN LATERAL (
    SELECT t.tenant_id FROM unnest(ARRAY[c.request_tenant, c.context_tenant, c.member_tenant]) AS t(tenant_id)
    WHERE t.tenant_id IS NOT NULL
    UNION
    SELECT pg_temp.pii_auth_id(c.case_id, a.tenant_id)
    FROM jsonb_to_recordset(c.authorizations) AS a(tenant_id integer)
) t;

INSERT INTO saas_control.tenants
    (tenant_id, tenant_slug, company_legal_name, dispatch_license_no, license_valid_until, plan_tier, status)
SELECT tenant_id, 'tap-pii-auth-' || tenant_id, 'Synthetic tenant', 'TAP-PII', current_date + 365, 'standard', status
FROM pii_auth_tenants;
INSERT INTO saas_control.tenant_placements
    (tenant_id, isolation_mode, horizondb_writer_host, horizondb_reader_host, horizondb_database_name,
     blob_account_url, blob_container_prefix, servicebus_namespace, keyvault_key_uri, entra_uami_client_id)
SELECT tenant_id, isolation_mode, 'writer.invalid', 'reader.invalid', 'tap_pii_auth', 'https://blob.invalid',
       'tap', 'bus.invalid', 'https://key.invalid', tenant_id
FROM pii_auth_tenants;
INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids, is_active)
SELECT member_tenant, member_actor, member_actor, role_code, assigned_branches, active
FROM pii_auth_cases
WHERE member_actor IS NOT NULL;

CREATE TEMP TABLE pii_auth_staff AS
SELECT DISTINCT c.context_tenant AS tenant_id, s.staff_id, c.staff_branch, c.identity_branch
FROM pii_auth_cases c
CROSS JOIN LATERAL unnest(ARRAY[c.staff_id, c.request_staff]) AS s(staff_id)
WHERE s.staff_id IS NOT NULL;

INSERT INTO matching_core.staff_profiles
    (tenant_id, staff_id, branch_id, display_code, masked_name, nearest_station_cd, desired_min_wage)
SELECT tenant_id, staff_id, staff_branch, 'TAP-PII-AUTH', 'Masked fixture', 'ST-TOKYO', 1500
FROM pii_auth_staff;
INSERT INTO matching_core.job_orders
    (tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title, work_station_cd, occupation_cd,
     min_pay_rate, max_pay_rate, bill_rate, start_date, end_date, contract_days)
SELECT context_tenant, order_id, order_branch, order_id, order_id, 'TAP-PII-AUTH', 'Fixture job',
       'ST-TOKYO', 'ISCO-2512', 1500, 1600, 2000, current_date, current_date + 31, 32
FROM pii_auth_cases;
INSERT INTO pii_vault.staff_pii_identities
    (tenant_id, staff_id, branch_id, legal_name_cipher, kana_name_cipher, birth_date_cipher,
     full_address_cipher, phone_cipher, email_cipher)
SELECT tenant_id, staff_id, identity_branch, convert_to('Synthetic ' || staff_id, 'UTF8'), '\x', '\x', '\x',
       convert_to('555-0100', 'UTF8'), convert_to('pii-auth@example.invalid', 'UTF8')
FROM pii_auth_staff;
INSERT INTO matching_core.match_proposals
    (tenant_id, proposal_id, order_id, staff_id, base_score_bp, final_score_bp, status)
SELECT context_tenant, proposal_id, order_id, staff_id, 8000, 8500, status
FROM pii_auth_cases;

-- Wide offsets avoid exact-clock timing assumptions in SQL. Lean checks strict/inclusive endpoints.
INSERT INTO pii_vault.staff_reveal_authorizations
    (tenant_id, authorization_id, staff_id, proposal_id, purpose_code, kind, grantee_user_id, approved_by_user_id,
     valid_from, expires_at, revoked_at)
SELECT pg_temp.pii_auth_id(c.case_id, a.tenant_id), pg_temp.pii_auth_id(c.case_id, a.id),
       pg_temp.pii_auth_id(c.case_id, a.staff_id), pg_temp.pii_auth_id(c.case_id, a.proposal_id),
       a.purpose_code, a.kind, pg_temp.pii_auth_id(c.case_id, a.grantee_id),
       CASE WHEN a.kind = 'jit_approval' THEN pg_temp.pii_auth_id(c.case_id, 0) END,
       statement_timestamp() + a.valid_from_hours * interval '1 hour',
       statement_timestamp() + a.expires_at_hours * interval '1 hour',
       CASE WHEN a.revoked THEN statement_timestamp() END
FROM pii_auth_cases c
CROSS JOIN LATERAL jsonb_to_recordset(c.authorizations) AS a(
    tenant_id integer, id integer, staff_id integer, proposal_id integer, purpose_code text, kind text,
    grantee_id integer, valid_from_hours integer, expires_at_hours integer, revoked boolean
);

SELECT coalesce(max(audit_id), 0) AS pii_auth_audit_start FROM pii_vault.pii_access_audit_ledger \gset

CREATE FUNCTION pg_temp.probe_pii_authorizations()
RETURNS SETOF text LANGUAGE plpgsql AS $$
DECLARE
    c pii_auth_cases%ROWTYPE;
    actual jsonb;
    expected jsonb;
    contact record;
BEGIN
    FOR c IN SELECT * FROM pii_auth_cases ORDER BY case_id LOOP
        PERFORM set_config('app.current_tenant_id', coalesce(c.request_tenant::text, ''), true);
        PERFORM set_config('app.user_id', coalesce(c.request_actor::text, ''), true);
        PERFORM set_config('app.current_role', c.role_claim, true);
        PERFORM set_config('app.branch_id', coalesce(c.request_branch::text, ''), true);
        BEGIN
            SELECT * INTO STRICT contact
            FROM pii_vault.reveal_staff_contact(c.request_staff, c.request_proposal, c.purpose_code, c.request_jit);
            actual := jsonb_build_array(contact.staff_id, contact.decrypted_name,
                contact.decrypted_phone, contact.decrypted_email, contact.remaining_15m_quota);
        EXCEPTION WHEN SQLSTATE '42501' OR SQLSTATE '23514' THEN
            actual := jsonb_build_array(SQLSTATE, SQLERRM);
        END;
        expected := CASE c.expected_result
            WHEN 'allowed' THEN jsonb_build_array(c.request_staff, 'Synthetic ' || c.request_staff,
                '555-0100', 'pii-auth@example.invalid', 14)
            WHEN 'incomplete_principal' THEN jsonb_build_array('42501',
                'PII_ACCESS_DENIED: Complete authorized principal and branch required')
            WHEN 'unsupported_purpose' THEN jsonb_build_array('23514',
                'PII_CONTEXT_INVALID: Unsupported reveal purpose')
            WHEN 'context_mismatch' THEN jsonb_build_array('42501',
                'PII_CONTEXT_INVALID: Shared tenant, active membership, branch, proposal and contact required')
            WHEN 'no_current_authorization' THEN jsonb_build_array('42501',
                'PII_ACCESS_DENIED: Current proposal-scoped consent or JIT approval required')
        END;
        RETURN NEXT is(actual, expected, format('%s: exact RPC disposition or synthetic contact', c.label));
    END LOOP;
END;
$$;

CREATE ROLE staffmatch_pgtap_pii_authorization NOLOGIN NOSUPERUSER NOBYPASSRLS;
GRANT USAGE ON SCHEMA public, pii_vault TO staffmatch_pgtap_pii_authorization;
SELECT ok(NOT has_function_privilege('staffmatch_pgtap_pii_authorization',
    'pii_vault.reveal_staff_contact(uuid, uuid, text, uuid)', 'EXECUTE'),
    'The disposable caller starts without inherited RPC EXECUTE');
GRANT SELECT ON pii_auth_cases TO staffmatch_pgtap_pii_authorization;
GRANT EXECUTE ON FUNCTION pii_vault.reveal_staff_contact(uuid, uuid, text, uuid) TO staffmatch_pgtap_pii_authorization;

SET LOCAL ROLE staffmatch_pgtap_pii_authorization;
SELECT * FROM pg_temp.probe_pii_authorizations();
RESET ROLE;

CREATE TEMP TABLE pii_auth_audit AS
SELECT * FROM pii_vault.pii_access_audit_ledger WHERE audit_id > :pii_auth_audit_start;

SELECT is(
    (SELECT jsonb_agg(jsonb_build_array(a.tenant_id, a.operator_id, a.operator_role, a.staff_id, a.proposal_id,
                                     a.purpose_code, a.authorization_id))
       FROM pii_auth_audit a WHERE a.operator_id = c.request_actor),
    CASE WHEN c.expected_result = 'allowed' THEN
        jsonb_build_array(jsonb_build_array(c.request_tenant, c.request_actor, c.role_claim, c.request_staff,
                                         c.request_proposal, c.purpose_code, c.expected_authorization_id))
    END,
    format('%s: one exactly bound audit row on success, no row on denial', c.label)
)
FROM pii_auth_cases c
ORDER BY c.case_id;
SELECT is(count(*), 0::bigint, 'No RPC probe writes an audit row for an unrelated actor')
FROM pii_auth_audit a
WHERE NOT EXISTS (SELECT 1 FROM pii_auth_cases c WHERE c.request_actor = a.operator_id);

SELECT * FROM finish();
ROLLBACK;
