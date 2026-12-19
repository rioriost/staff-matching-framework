\set tenant '11111111-1111-1111-1111-111111111111'
\set other_tenant '22222222-2222-2222-2222-222222222222'
\set staff 'aaaaaaaa-0001-0001-0001-000000000001'
\set other_staff 'aaaaaaaa-0001-0001-0001-000000000002'
\set order_id 'cccccccc-0001-0001-0001-000000000001'
\set actor '00000000-0000-0000-0000-000000000088'
\set actor_15m '00000000-0000-0000-0000-000000000089'
\set actor_24h '00000000-0000-0000-0000-000000000090'
\set manager '00000000-0000-0000-0000-000000000081'
\set compliance '00000000-0000-0000-0000-000000000082'
\set inactive '00000000-0000-0000-0000-000000000083'
\set unassigned '00000000-0000-0000-0000-000000000084'
\set approver '00000000-0000-0000-0000-000000000085'
\set branch 'b0000000-0000-0000-0000-000000000001'
\set other_branch 'b0000000-0000-0000-0000-000000000002'

BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT plan(59);

-- Give the legacy fallback user a valid membership so missing user context must still fail.
INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids, is_active)
SELECT :'tenant', user_id, user_id, role_code,
       CASE user_id
           WHEN :'actor' THEN ARRAY[:'branch', :'other_branch']::uuid[]
           WHEN :'unassigned' THEN ARRAY[:'other_branch']::uuid[]
           ELSE ARRAY[:'branch']::uuid[]
       END,
       user_id <> :'inactive'
FROM (VALUES
    (:'actor'::uuid, 'tenant_operator'),
    (:'actor_15m', 'tenant_operator'),
    (:'actor_24h', 'tenant_operator'),
    (:'manager', 'tenant_branch_manager'),
    (:'compliance', 'tenant_finance'),
    (:'inactive', 'tenant_operator'),
    (:'unassigned', 'tenant_operator'),
    ('00000000-0000-0000-0000-000000000001', 'tenant_operator')
) AS fixture(user_id, role_code);

UPDATE pii_vault.staff_pii_identities
   SET legal_name_cipher = convert_to('Synthetic name', 'UTF8'),
       phone_cipher = convert_to('555-0100', 'UTF8'),
       email_cipher = convert_to('tap@example.invalid', 'UTF8')
 WHERE tenant_id = :'tenant' AND staff_id = :'staff';

INSERT INTO matching_core.match_proposals (tenant_id, proposal_id, order_id, staff_id, base_score_bp, final_score_bp, status)
SELECT :'tenant', md5('tap-pii-' || proposal_key)::uuid, :'order_id', :'staff', 8000, 8500, status
FROM (VALUES
    ('proposed', 'proposed'), ('shortlisted', 'shortlisted'), ('offered', 'offered'),
    ('placed', 'placed'), ('rejected', 'rejected'), ('no-consent', 'proposed'),
    ('wrong-staff', 'proposed'), ('wrong-tenant', 'proposed'), ('revoked', 'proposed'),
    ('expired', 'proposed'), ('future', 'proposed')
) AS fixture(proposal_key, status);

-- Deliberately scoped consent rows keep the proposal/staff checks independent of consent.
INSERT INTO pii_vault.staff_reveal_authorizations (
    authorization_id, tenant_id, staff_id, proposal_id, purpose_code, kind, expires_at
)
SELECT md5('tap-pii-consent-' || consent_key)::uuid, tenant_id, staff_id,
       md5('tap-pii-' || proposal_key)::uuid, 'candidate_offer_call', 'candidate_consent', now() + interval '1 hour'
FROM (VALUES
    ('proposed', 'proposed', :'tenant'::uuid, :'staff'::uuid),
    ('shortlisted', 'shortlisted', :'tenant', :'staff'),
    ('rejected', 'rejected', :'tenant', :'staff'),
    ('missing', 'missing', :'tenant', :'staff'),
    ('different-staff', 'proposed', :'tenant', :'other_staff'),
    ('wrong-staff', 'wrong-staff', :'tenant', :'other_staff'),
    ('wrong-tenant', 'wrong-tenant', :'other_tenant', :'staff')
) AS fixture(consent_key, proposal_key, tenant_id, staff_id);

INSERT INTO pii_vault.staff_reveal_authorizations (
    tenant_id, staff_id, proposal_id, purpose_code, kind, valid_from, expires_at, revoked_at
)
SELECT :'tenant', :'staff', md5('tap-pii-' || proposal_key)::uuid, 'candidate_offer_call', 'candidate_consent',
       now() + start_offset, now() + end_offset, CASE WHEN revoked THEN now() END
FROM (VALUES
    ('revoked', interval '-1 hour', interval '1 hour', true),
    ('expired', interval '-2 hours', interval '-1 hour', false),
    ('future', interval '1 hour', interval '2 hours', false)
) AS fixture(proposal_key, start_offset, end_offset, revoked);

INSERT INTO pii_vault.staff_reveal_authorizations (
    authorization_id, tenant_id, staff_id, proposal_id, purpose_code, kind, grantee_user_id,
    approved_by_user_id, valid_from, expires_at, revoked_at
)
SELECT md5('tap-pii-jit-' || approval_key)::uuid, :'tenant', :'staff', md5('tap-pii-' || proposal_key)::uuid,
       purpose, 'jit_approval', grantee_id, :'approver',
       now() + start_hour * interval '1 hour', now() + end_hour * interval '1 hour', CASE WHEN revoked THEN now() END
FROM (VALUES
    ('offer', 'offered', 'contract_issuance', :'manager'::uuid, -1, 1, false),
    ('safety', 'placed', 'emergency_safety', :'manager', -1, 1, false),
    ('compliance', 'placed', 'contract_issuance', :'compliance', -1, 1, false),
    ('operator', 'proposed', 'contract_issuance', :'actor', -1, 1, false),
    ('revoked', 'offered', 'contract_issuance', :'manager', -1, 1, true),
    ('expired', 'offered', 'contract_issuance', :'manager', -2, -1, false),
    ('future', 'offered', 'contract_issuance', :'manager', 1, 2, false)
) AS fixture(approval_key, proposal_key, purpose, grantee_id, start_hour, end_hour, revoked);

CREATE FUNCTION pg_temp.reveal_fixture(
    proposal_key text DEFAULT 'proposed',
    staff uuid DEFAULT 'aaaaaaaa-0001-0001-0001-000000000001',
    purpose text DEFAULT 'candidate_offer_call',
    jit_id uuid DEFAULT NULL
)
RETURNS TABLE (staff_id uuid, decrypted_name text, decrypted_phone text, decrypted_email text, remaining_15m_quota integer)
LANGUAGE sql AS $$
    SELECT * FROM pii_vault.reveal_staff_contact(staff, md5('tap-pii-' || proposal_key)::uuid, purpose, jit_id);
$$;

CREATE ROLE staffmatch_pgtap_pii NOLOGIN NOSUPERUSER NOBYPASSRLS;
GRANT USAGE ON SCHEMA public, pii_vault TO staffmatch_pgtap_pii;
SELECT ok(to_regprocedure('pii_vault.reveal_staff_contact(uuid, uuid, text)') IS NULL,
          'The old three-argument RPC overload is gone');
SELECT ok(NOT has_function_privilege('staffmatch_pgtap_pii', 'pii_vault.reveal_staff_contact(uuid, uuid, text, uuid)', 'EXECUTE'),
          'An ungranted caller does not inherit RPC EXECUTE');
GRANT EXECUTE ON FUNCTION pii_vault.reveal_staff_contact(uuid, uuid, text, uuid) TO staffmatch_pgtap_pii;
SET LOCAL ROLE staffmatch_pgtap_pii;
SET LOCAL app.current_tenant_id = :'tenant';
SET LOCAL app.user_id = :'actor';
SET LOCAL app.branch_id = :'branch';
SET LOCAL app."current_role" = 'Operator';

SELECT throws_ok('SELECT 1 FROM pii_vault.staff_pii_identities', '42501', NULL, 'RPC caller cannot read the identity table directly');
SELECT throws_ok('SELECT 1 FROM pii_vault.staff_reveal_authorizations', '42501', NULL, 'RPC caller cannot read authorizations directly');
SELECT throws_ok('UPDATE pii_vault.staff_reveal_authorizations SET revoked_at = NULL WHERE false',
                 '42501', NULL, 'RPC caller cannot modify authorizations');
SELECT throws_ok('DELETE FROM pii_vault.pii_access_audit_ledger', '42501', NULL, 'RPC caller cannot delete audit rows directly');

SELECT results_eq(
    format($$SELECT * FROM pii_vault.reveal_staff_contact(%L::uuid, md5('tap-pii-proposed')::uuid, 'candidate_offer_call')$$, :'staff'),
    format('VALUES (%L::uuid, %L::text, %L::text, %L::text, 14)', :'staff', 'Synthetic name', '555-0100', 'tap@example.invalid'),
    'Operator with consent can omit JIT and receives only the contact fields and 14 remaining'
);
SET LOCAL app."current_role" = 'tenant_operator';
SELECT is((SELECT remaining_15m_quota FROM pg_temp.reveal_fixture('shortlisted')), 13,
          'tenant_operator with consent can reveal a shortlisted candidate');
SELECT throws_ok(format('SELECT * FROM pg_temp.reveal_fixture(%L)', proposal_key), '42501', NULL, description)
FROM (VALUES
    ('no-consent', 'Consent for another proposal is insufficient'),
    ('wrong-staff', 'Consent for another staff member is insufficient'),
    ('wrong-tenant', 'Consent in another tenant is insufficient'),
    ('revoked', 'Revoked consent is insufficient'),
    ('expired', 'Expired consent is insufficient'),
    ('future', 'Consent not yet valid is insufficient')
) AS fixture(proposal_key, description);
SELECT throws_ok($$SELECT * FROM pg_temp.reveal_fixture(purpose => 'emergency_safety')$$,
                 '42501', NULL, 'Consent for a different purpose is insufficient');
SELECT throws_ok(
    $$SELECT * FROM pg_temp.reveal_fixture(purpose => 'contract_issuance', jit_id => md5('tap-pii-jit-operator')::uuid)$$,
    '42501', NULL, 'An operator cannot substitute a matching JIT approval for candidate consent'
);

SET LOCAL app.user_id = :'manager';
SELECT throws_ok('SELECT * FROM pg_temp.reveal_fixture()', '42501', NULL, 'A manager membership does not authorize an operator role claim');
SET LOCAL app."current_role" = 'BranchManager';
SELECT throws_ok(
    format('SELECT * FROM pg_temp.reveal_fixture(%L, purpose => %L, jit_id => %L::uuid)', proposal_key, purpose, jit_id),
    '42501', NULL, description
)
FROM (VALUES
    ('offered', 'contract_issuance', NULL::uuid, 'BranchManager must supply the approval ID even when an approval exists'),
    ('offered', 'contract_issuance', md5('tap-pii-jit-safety')::uuid, 'BranchManager cannot supply a different approval ID'),
    ('offered', 'emergency_safety', md5('tap-pii-jit-offer')::uuid, 'JIT approval must match the requested purpose'),
    ('placed', 'contract_issuance', md5('tap-pii-jit-offer')::uuid, 'JIT approval must match the requested proposal'),
    ('offered', 'contract_issuance', md5('tap-pii-jit-revoked')::uuid, 'Revoked JIT approval is insufficient'),
    ('offered', 'contract_issuance', md5('tap-pii-jit-expired')::uuid, 'Expired JIT approval is insufficient'),
    ('offered', 'contract_issuance', md5('tap-pii-jit-future')::uuid, 'JIT approval not yet valid is insufficient'),
    ('proposed', 'candidate_offer_call', md5('tap-pii-consent-proposed')::uuid, 'BranchManager cannot use a consent ID as JIT approval')
) AS fixture(proposal_key, purpose, jit_id, description);
SELECT is((SELECT remaining_15m_quota FROM pg_temp.reveal_fixture(
               'offered', purpose => 'contract_issuance', jit_id => md5('tap-pii-jit-offer')::uuid)), 14,
          'BranchManager with the exact JIT approval can reveal an offered candidate');
SET LOCAL app."current_role" = 'tenant_branch_manager';
SELECT is((SELECT remaining_15m_quota FROM pg_temp.reveal_fixture(
               'placed', purpose => 'emergency_safety', jit_id => md5('tap-pii-jit-safety')::uuid)), 13,
          'tenant_branch_manager with the exact JIT approval can reveal a placed candidate');

SET LOCAL app.user_id = :'compliance';
SET LOCAL app."current_role" = 'ComplianceOfficer';
SELECT throws_ok(
    $$SELECT * FROM pg_temp.reveal_fixture('placed', purpose => 'emergency_safety', jit_id => md5('tap-pii-jit-safety')::uuid)$$,
    '42501', NULL, 'ComplianceOfficer cannot use a JIT approval granted to another user'
);
SELECT is((SELECT remaining_15m_quota FROM pg_temp.reveal_fixture(
               'placed', purpose => 'contract_issuance', jit_id => md5('tap-pii-jit-compliance')::uuid)), 14,
          'ComplianceOfficer with tenant_finance membership and the exact JIT approval can reveal');
SET LOCAL app."current_role" = 'tenant_finance';
SELECT throws_ok(
    $$SELECT * FROM pg_temp.reveal_fixture('placed', purpose => 'contract_issuance', jit_id => md5('tap-pii-jit-compliance')::uuid)$$,
    '42501', NULL, 'Raw tenant_finance is denied even with matching membership and JIT approval'
);

SET LOCAL app.user_id = :'actor';
SELECT format(
    'SET LOCAL app."current_role" = %L; SELECT throws_ok(%L, %L, NULL, %L)',
    role, 'SELECT * FROM pg_temp.reveal_fixture()', '42501', role || ' is denied despite matching tenant, branch and proposal'
)
FROM unnest(ARRAY['SecurityAdmin', 'tenant_security_admin', 'FabricAnalyticsReader', 'Viewer', 'tenant_analyst']) roles(role)
\gexec

SET LOCAL app."current_role" = 'Operator';
SET LOCAL app.branch_id = :'other_branch';
SELECT throws_ok('SELECT * FROM pg_temp.reveal_fixture()', '42501', NULL, 'A different branch cannot reveal the same proposal');
SET LOCAL app.branch_id = :'branch';
SELECT throws_ok(
    format('SELECT * FROM pg_temp.reveal_fixture(staff => %L)', :'other_staff'),
    '42501', NULL, 'A proposal does not authorize revealing a different staff member'
);
SELECT throws_ok($$SELECT * FROM pg_temp.reveal_fixture('rejected')$$, '42501', NULL, 'Rejected proposal does not authorize a reveal');
SELECT throws_ok($$SELECT * FROM pg_temp.reveal_fixture('missing')$$, '42501', NULL, 'Nonexistent proposal does not authorize a reveal');
SET LOCAL app.current_tenant_id = :'other_tenant';
SELECT throws_ok('SELECT * FROM pg_temp.reveal_fixture()', '42501', NULL, 'A different tenant cannot reveal the same proposal');
SET LOCAL app.current_tenant_id = :'tenant';
SELECT format($$
    RESET app.%1$I;
    SELECT throws_ok('SELECT * FROM pg_temp.reveal_fixture()', '42501', NULL, %2$L);
    SET LOCAL app.%1$I = %3$L;
$$, setting, 'Missing app.' || setting || ' denies a reveal', context_value)
FROM (VALUES
    ('current_tenant_id', :'tenant'), ('user_id', :'actor'), ('current_role', 'Operator'), ('branch_id', :'branch')
) AS fixture(setting, context_value)
\gexec
SELECT throws_ok(
    $$SELECT * FROM pg_temp.reveal_fixture(purpose => 'unsupported')$$,
    '23514', NULL, 'Unsupported purpose returns a check violation'
);

SET LOCAL app.user_id = :'inactive';
SELECT throws_ok('SELECT * FROM pg_temp.reveal_fixture()', '42501', NULL, 'An inactive membership cannot reveal');
SET LOCAL app.user_id = :'unassigned';
SELECT throws_ok('SELECT * FROM pg_temp.reveal_fixture()', '42501', NULL, 'Membership must be assigned to the session branch');
SET LOCAL app.user_id = '00000000-0000-0000-0000-000000000086';
SELECT throws_ok('SELECT * FROM pg_temp.reveal_fixture()', '42501', NULL, 'A user without membership cannot reveal');
SET LOCAL app.user_id = :'actor';

RESET ROLE;
UPDATE saas_control.tenants SET status = 'suspended' WHERE tenant_id = :'tenant';
SET LOCAL ROLE staffmatch_pgtap_pii;
SELECT throws_ok('SELECT * FROM pg_temp.reveal_fixture()', '42501', NULL, 'A suspended tenant cannot reveal');
RESET ROLE;
UPDATE saas_control.tenants SET status = 'active' WHERE tenant_id = :'tenant';
UPDATE saas_control.tenant_placements SET isolation_mode = 'deployment_stamp' WHERE tenant_id = :'tenant';
SET LOCAL ROLE staffmatch_pgtap_pii;
SELECT throws_ok('SELECT * FROM pg_temp.reveal_fixture()', '42501', NULL, 'An unverified Stamp placement cannot reveal');
RESET ROLE;
UPDATE saas_control.tenant_placements SET isolation_mode = 'shared_rls' WHERE tenant_id = :'tenant';

-- Change one branch binding at a time; membership and the other bindings stay valid.
SELECT format($$
    UPDATE %1$s SET branch_id = %2$L WHERE tenant_id = %3$L AND %4$I = %5$L;
    SET LOCAL ROLE staffmatch_pgtap_pii;
    SELECT throws_ok('SELECT * FROM pg_temp.reveal_fixture()', '42501', NULL, %6$L);
    RESET ROLE;
    UPDATE %1$s SET branch_id = %7$L WHERE tenant_id = %3$L AND %4$I = %5$L;
$$, relation, :'other_branch', :'tenant', id_column, row_id, label || ' branch must match the session branch', :'branch')
FROM (VALUES
    ('matching_core.staff_profiles', 'staff_id', :'staff', 'Staff'),
    ('matching_core.job_orders', 'order_id', :'order_id', 'Order'),
    ('pii_vault.staff_pii_identities', 'staff_id', :'staff', 'Identity')
) AS fixture(relation, id_column, row_id, label)
\gexec

SELECT results_eq(
    format($$SELECT tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code, authorization_id
               FROM pii_vault.pii_access_audit_ledger
              WHERE operator_id IN (%L, %L, %L)
              ORDER BY audit_id$$, :'actor', :'manager', :'compliance'),
    format($$VALUES
        (%1$L::uuid, %2$L::uuid, 'Operator'::text, %5$L::uuid, md5('tap-pii-proposed')::uuid,
         'candidate_offer_call'::text, md5('tap-pii-consent-proposed')::uuid),
        (%1$L::uuid, %2$L::uuid, 'tenant_operator', %5$L::uuid, md5('tap-pii-shortlisted')::uuid,
         'candidate_offer_call', md5('tap-pii-consent-shortlisted')::uuid),
        (%1$L::uuid, %3$L::uuid, 'BranchManager', %5$L::uuid, md5('tap-pii-offered')::uuid,
         'contract_issuance', md5('tap-pii-jit-offer')::uuid),
        (%1$L::uuid, %3$L::uuid, 'tenant_branch_manager', %5$L::uuid, md5('tap-pii-placed')::uuid,
         'emergency_safety', md5('tap-pii-jit-safety')::uuid),
        (%1$L::uuid, %4$L::uuid, 'ComplianceOfficer', %5$L::uuid, md5('tap-pii-placed')::uuid,
         'contract_issuance', md5('tap-pii-jit-compliance')::uuid)$$, :'tenant', :'actor', :'manager', :'compliance', :'staff'),
    'Exactly the five successful reveals append audit rows linked to their consent or JIT approval'
);

-- Historical rows have no authorization ID but still count within their tenant and time window.
INSERT INTO pii_vault.pii_access_audit_ledger (
    tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code, revealed_at
)
SELECT tenant_id, operator_id, 'Operator', :'staff', md5('tap-pii-proposed')::uuid, 'candidate_offer_call', now() - age
FROM (VALUES
    (:'tenant'::uuid,       :'actor_15m'::uuid, 14, interval '1 minute'),
    (:'tenant'::uuid,       :'actor_15m'::uuid,  2, interval '25 hours'),
    (:'tenant'::uuid,       :'actor_24h'::uuid, 59, interval '1 hour'),
    (:'tenant'::uuid,       :'actor_24h'::uuid,  1, interval '25 hours'),
    (:'other_tenant'::uuid, :'actor_15m'::uuid, 15, interval '1 minute'),
    (:'other_tenant'::uuid, :'actor_24h'::uuid, 60, interval '1 hour')
) AS history(tenant_id, operator_id, reveals, age)
CROSS JOIN LATERAL generate_series(1, reveals);

SET LOCAL ROLE staffmatch_pgtap_pii;
SET LOCAL app.user_id = :'actor_15m';
SELECT is((SELECT remaining_15m_quota FROM pg_temp.reveal_fixture()), 0,
          'The 15th reveal inside 15 minutes succeeds; older and other-tenant events do not count');
SELECT throws_ok('SELECT * FROM pg_temp.reveal_fixture()', '54000', NULL, 'The 16th reveal inside 15 minutes is blocked');
SET LOCAL app.user_id = :'actor_24h';
SELECT is((SELECT remaining_15m_quota FROM pg_temp.reveal_fixture()), 14,
          'The 60th reveal within 24 hours succeeds with 14 slots still available in 15 minutes');
SELECT throws_ok('SELECT * FROM pg_temp.reveal_fixture()', '54000', NULL, 'The 61st daily reveal is blocked even with short-window capacity');

RESET ROLE;
SELECT results_eq(
    format($$SELECT operator_id, authorization_id FROM pii_vault.pii_access_audit_ledger
              WHERE tenant_id = %L AND operator_id IN (%L, %L) AND revealed_at >= now()
              ORDER BY operator_id$$, :'tenant', :'actor_15m', :'actor_24h'),
    format($$VALUES (%L::uuid, md5('tap-pii-consent-proposed')::uuid), (%L::uuid, md5('tap-pii-consent-proposed')::uuid)$$,
           :'actor_15m', :'actor_24h'),
    'Both quota actors use the same consent and each appends exactly one audit event'
);

SELECT * FROM finish();
ROLLBACK;
