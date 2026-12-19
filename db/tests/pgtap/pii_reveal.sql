\set tenant '11111111-1111-1111-1111-111111111111'
\set other_tenant '22222222-2222-2222-2222-222222222222'
\set staff 'aaaaaaaa-0001-0001-0001-000000000001'
\set actor '00000000-0000-0000-0000-000000000088'
\set actor_15m '00000000-0000-0000-0000-000000000089'
\set actor_24h '00000000-0000-0000-0000-000000000090'
\set branch 'b0000000-0000-0000-0000-000000000001'

BEGIN;
SELECT plan(25);

UPDATE pii_vault.staff_pii_identities
   SET legal_name_cipher = convert_to('Synthetic name', 'UTF8'),
       phone_cipher = convert_to('555-0100', 'UTF8'),
       email_cipher = convert_to('tap@example.invalid', 'UTF8')
 WHERE tenant_id = :'tenant' AND staff_id = :'staff';

INSERT INTO matching_core.match_proposals (tenant_id, proposal_id, order_id, staff_id, base_score_bp, final_score_bp, status)
SELECT :'tenant', md5('tap-pii-' || status)::uuid, 'cccccccc-0001-0001-0001-000000000001', :'staff', 8000, 8500, status
FROM unnest(ARRAY['proposed', 'shortlisted', 'offered', 'placed', 'rejected']) statuses(status);

CREATE FUNCTION pg_temp.reveal_fixture(
    proposal_status text DEFAULT 'proposed',
    staff uuid DEFAULT 'aaaaaaaa-0001-0001-0001-000000000001',
    purpose text DEFAULT 'candidate_offer_call'
)
RETURNS TABLE (staff_id uuid, decrypted_name text, decrypted_phone text, decrypted_email text, remaining_15m_quota integer)
LANGUAGE sql AS $$
    SELECT * FROM pii_vault.reveal_staff_contact(staff, md5('tap-pii-' || proposal_status)::uuid, purpose);
$$;

CREATE ROLE staffmatch_pgtap_pii NOLOGIN NOSUPERUSER NOBYPASSRLS;
GRANT USAGE ON SCHEMA public, pii_vault TO staffmatch_pgtap_pii;
GRANT EXECUTE ON FUNCTION pii_vault.reveal_staff_contact(uuid, uuid, text) TO staffmatch_pgtap_pii;
SET LOCAL ROLE staffmatch_pgtap_pii;
SET LOCAL app.current_tenant_id = :'tenant';
SET LOCAL app.user_id = :'actor';
SET LOCAL app.branch_id = :'branch';
SET LOCAL app."current_role" = 'Operator';

SELECT throws_ok('SELECT 1 FROM pii_vault.staff_pii_identities', '42501', NULL, 'RPC caller cannot read the identity table directly');
SELECT throws_ok('DELETE FROM pii_vault.pii_access_audit_ledger', '42501', NULL, 'RPC caller cannot delete audit rows directly');

SELECT results_eq(
    'SELECT * FROM pg_temp.reveal_fixture()',
    format('VALUES (%L::uuid, %L::text, %L::text, %L::text, 14)', :'staff', 'Synthetic name', '555-0100', 'tap@example.invalid'),
    'Operator with matching tenant, branch and proposed staff receives only the contact fields and 14 remaining'
);
SET LOCAL app."current_role" = 'tenant_operator';
SELECT is((SELECT remaining_15m_quota FROM pg_temp.reveal_fixture('shortlisted')), 13,
          'tenant_operator can reveal a shortlisted candidate');
SET LOCAL app."current_role" = 'BranchManager';
SELECT is((SELECT remaining_15m_quota FROM pg_temp.reveal_fixture('offered', purpose => 'contract_issuance')), 12,
          'BranchManager can reveal an offered candidate');
SET LOCAL app."current_role" = 'tenant_branch_manager';
SELECT is((SELECT remaining_15m_quota FROM pg_temp.reveal_fixture('placed', purpose => 'emergency_safety')), 11,
          'tenant_branch_manager can reveal a placed candidate');

SELECT format(
    'SET LOCAL app."current_role" = %L; SELECT throws_ok(%L, %L, NULL, %L)',
    role, 'SELECT * FROM pg_temp.reveal_fixture()', '42501', role || ' is denied despite matching tenant, branch and proposal'
)
FROM unnest(ARRAY['SecurityAdmin', 'tenant_security_admin', 'FabricAnalyticsReader', 'Viewer', 'tenant_finance', 'tenant_analyst']) roles(role)
\gexec

SET LOCAL app."current_role" = 'Operator';
SET LOCAL app.branch_id = 'b0000000-0000-0000-0000-000000000002';
SELECT throws_ok('SELECT * FROM pg_temp.reveal_fixture()', '42501', NULL, 'A different branch cannot reveal the same proposal');
SET LOCAL app.branch_id = :'branch';
SELECT throws_ok(
    $$SELECT * FROM pg_temp.reveal_fixture(staff => 'aaaaaaaa-0001-0001-0001-000000000002')$$,
    '42501', NULL, 'A proposal does not authorize revealing a different staff member'
);
SELECT throws_ok($$SELECT * FROM pg_temp.reveal_fixture('rejected')$$, '42501', NULL, 'Rejected proposal does not authorize a reveal');
SELECT throws_ok($$SELECT * FROM pg_temp.reveal_fixture('missing')$$, '42501', NULL, 'Nonexistent proposal does not authorize a reveal');
SET LOCAL app.current_tenant_id = :'other_tenant';
SELECT throws_ok('SELECT * FROM pg_temp.reveal_fixture()', '42501', NULL, 'A different tenant cannot reveal the same proposal');
RESET app.current_tenant_id;
SELECT throws_ok('SELECT * FROM pg_temp.reveal_fixture()', '42501', NULL, 'No tenant context cannot authorize a reveal');
SET LOCAL app.current_tenant_id = :'tenant';
SELECT throws_ok(
    $$SELECT * FROM pg_temp.reveal_fixture(purpose => 'unsupported')$$,
    '23514', NULL, 'Unsupported purpose fails the audit constraint and does not reveal contact fields'
);

RESET ROLE;
SELECT results_eq(
    format($$SELECT operator_role, staff_id, proposal_id, purpose_code
               FROM pii_vault.pii_access_audit_ledger
              WHERE tenant_id = %L AND operator_id = %L
              ORDER BY audit_id$$, :'tenant', :'actor'),
    format($$VALUES
        ('Operator'::text, %1$L::uuid, md5('tap-pii-proposed')::uuid, 'candidate_offer_call'::text),
        ('tenant_operator', %1$L::uuid, md5('tap-pii-shortlisted')::uuid, 'candidate_offer_call'),
        ('BranchManager', %1$L::uuid, md5('tap-pii-offered')::uuid, 'contract_issuance'),
        ('tenant_branch_manager', %1$L::uuid, md5('tap-pii-placed')::uuid, 'emergency_safety')$$, :'staff'),
    'Exactly the four successful reveals append audit rows with the corresponding actor, role, staff, proposal and purpose'
);

-- Seed both windows independently, including out-of-window and other-tenant rows.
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
    format($$SELECT operator_id, count(*) FROM pii_vault.pii_access_audit_ledger
              WHERE tenant_id = %L AND operator_id IN (%L, %L) AND revealed_at >= now()
              GROUP BY operator_id ORDER BY operator_id$$, :'tenant', :'actor_15m', :'actor_24h'),
    format('VALUES (%L::uuid, 1::bigint), (%L::uuid, 1::bigint)', :'actor_15m', :'actor_24h'),
    'One new audit event per quota boundary; rejected reveals append none'
);

SELECT * FROM finish();
ROLLBACK;
