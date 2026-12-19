\set tenant_1 '11111111-1111-1111-1111-111111111111'
\set tenant_2 '22222222-2222-2222-2222-222222222222'
\set branch 'b0000000-0000-0000-0000-000000000001'
\set oracle `jq -ce '{pii_vectors_count, pii_vectors}' contracts/lean-oracle-vectors.json`

BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT plan(484);

CREATE TEMP TABLE oracle_vectors AS
SELECT * FROM jsonb_to_recordset(:'oracle'::jsonb -> 'pii_vectors') AS v(
    case_id integer, mode text, principal_tenant integer, principal_stamp integer,
    resource_tenant integer, resource_stamp integer, role text, consent boolean, jit_ticket boolean,
    velocity_tokens integer, expected_isolation_ok boolean, expected_pii_reveal_ok boolean
);
SELECT is(count(*), (:'oracle'::jsonb ->> 'pii_vectors_count')::bigint, 'PII vector count matches the oracle manifest')
FROM oracle_vectors;
SELECT is(count(*), 240::bigint, 'DeploymentStamp vectors are excluded from this shared database test')
FROM oracle_vectors WHERE mode = 'DeploymentStamp';
SELECT is(count(DISTINCT (principal_tenant, principal_stamp, resource_tenant, resource_stamp,
                          role, consent, jit_ticket, velocity_tokens)), 240::bigint,
          'The oracle contains 240 distinct SharedPoolRls inputs')
FROM oracle_vectors WHERE mode = 'SharedPoolRls';

CREATE TEMP TABLE oracle_tenants AS
SELECT tenant_no, tenant_id, md5('tap-oracle-staff-' || tenant_no)::uuid AS staff_id,
       md5('tap-oracle-order-' || tenant_no)::uuid AS order_id
FROM (VALUES (1, :'tenant_1'::uuid), (2, :'tenant_2'::uuid)) AS t(tenant_no, tenant_id);

CREATE TEMP TABLE oracle_cases AS
SELECT v.*, p.tenant_id AS principal_id, r.tenant_id AS resource_id, r.staff_id, r.order_id,
       md5('tap-oracle-actor-' || case_id)::uuid AS actor_id,
       md5('tap-oracle-proposal-' || case_id)::uuid AS proposal_id,
       CASE WHEN jit_ticket THEN md5('tap-oracle-jit-' || case_id)::uuid END AS jit_id,
       CASE role
           WHEN 'Operator' THEN 'tenant_operator'
           WHEN 'BranchManager' THEN 'tenant_branch_manager'
           WHEN 'ComplianceOfficer' THEN 'tenant_finance'
           WHEN 'SecurityAdmin' THEN 'tenant_security_admin'
           WHEN 'Viewer' THEN 'tenant_analyst'
       END AS role_code
FROM oracle_vectors v
JOIN oracle_tenants p ON p.tenant_no = v.principal_tenant
JOIN oracle_tenants r ON r.tenant_no = v.resource_tenant
WHERE v.mode = 'SharedPoolRls';
ALTER TABLE oracle_cases ADD PRIMARY KEY (case_id);
SELECT is(count(*), 240::bigint, 'All SharedPoolRls vectors have runnable fixtures') FROM oracle_cases;

-- Keep tenant and branch context valid on both sides of a cross-tenant probe.
UPDATE saas_control.tenant_placements SET isolation_mode = 'shared_rls' WHERE tenant_id = :'tenant_2';
INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids, is_active)
SELECT t.tenant_id, c.actor_id, c.actor_id, c.role_code, ARRAY[:'branch'::uuid], true
FROM oracle_cases c CROSS JOIN oracle_tenants t;

INSERT INTO matching_core.staff_profiles
    (tenant_id, staff_id, branch_id, display_code, masked_name, nearest_station_cd, desired_min_wage)
SELECT tenant_id, staff_id, :'branch', 'TAP-ORACLE', 'Masked fixture', 'ST-TOKYO', 1500
FROM oracle_tenants;
INSERT INTO matching_core.job_orders
    (tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title, work_station_cd, occupation_cd,
     min_pay_rate, max_pay_rate, bill_rate, start_date, end_date, contract_days)
SELECT tenant_id, order_id, :'branch', order_id, order_id, 'TAP-ORACLE', 'Fixture job', 'ST-TOKYO', 'ISCO-2512',
       1500, 1600, 2000, current_date, current_date + 31, 32
FROM oracle_tenants;
INSERT INTO pii_vault.staff_pii_identities
    (tenant_id, staff_id, branch_id, legal_name_cipher, kana_name_cipher, birth_date_cipher,
     full_address_cipher, phone_cipher, email_cipher)
SELECT tenant_id, staff_id, :'branch', convert_to('Synthetic name', 'UTF8'), '\x', '\x', '\x',
       convert_to('555-0100', 'UTF8'), convert_to('oracle@example.invalid', 'UTF8')
FROM oracle_tenants;
INSERT INTO matching_core.match_proposals (tenant_id, proposal_id, order_id, staff_id, base_score_bp, final_score_bp)
SELECT resource_id, proposal_id, order_id, staff_id, 8000, 8500 FROM oracle_cases;

INSERT INTO pii_vault.staff_reveal_authorizations
    (tenant_id, authorization_id, staff_id, proposal_id, purpose_code, kind, grantee_user_id, approved_by_user_id, expires_at)
SELECT resource_id, a.id, staff_id, proposal_id, 'candidate_offer_call', a.kind, a.grantee, a.approver,
       now() + interval '1 hour'
FROM oracle_cases
CROSS JOIN LATERAL (VALUES
    (gen_random_uuid(), 'candidate_consent', NULL::uuid, NULL::uuid, consent),
    (jit_id, 'jit_approval', actor_id, md5('tap-oracle-approver')::uuid, jit_ticket)
) AS a(id, kind, grantee, approver, present)
WHERE a.present;

-- Spend the difference between the SQL 15-minute quota and the Lean token balance.
INSERT INTO pii_vault.pii_access_audit_ledger
    (tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code, revealed_at)
SELECT principal_id, actor_id, role, staff_id, proposal_id, 'candidate_offer_call', now() - interval '1 minute'
FROM oracle_cases CROSS JOIN LATERAL generate_series(1, greatest(0, 15 - velocity_tokens));

CREATE FUNCTION pg_temp.oracle_reveal(staff uuid, proposal uuid, jit uuid)
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    PERFORM 1 FROM pii_vault.reveal_staff_contact(staff, proposal, 'candidate_offer_call', jit);
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Oracle reveal returned neither a contact nor an explicit denial';
    END IF;
    RETURN true;
EXCEPTION WHEN SQLSTATE '42501' OR SQLSTATE '54000' THEN
    IF (SQLSTATE = '42501' AND (starts_with(SQLERRM, 'PII_ACCESS_DENIED:') OR starts_with(SQLERRM, 'PII_CONTEXT_INVALID:')))
       OR (SQLSTATE = '54000' AND starts_with(SQLERRM, 'PII_RATE_LIMIT_EXCEEDED:')) THEN
        RETURN false;
    END IF;
    RAISE;
END;
$$;

CREATE ROLE staffmatch_pgtap_pii_oracle NOLOGIN NOSUPERUSER NOBYPASSRLS;
GRANT USAGE ON SCHEMA public, matching_core, pii_vault TO staffmatch_pgtap_pii_oracle;
GRANT SELECT ON matching_core.staff_profiles TO staffmatch_pgtap_pii_oracle;
GRANT EXECUTE ON FUNCTION pii_vault.reveal_staff_contact(uuid, uuid, text, uuid) TO staffmatch_pgtap_pii_oracle;
SET LOCAL app.branch_id = :'branch';

SELECT format($$
    SET LOCAL ROLE staffmatch_pgtap_pii_oracle;
    SET LOCAL app.current_tenant_id = %1$L;
    SET LOCAL app.user_id = %2$L;
    SET LOCAL app."current_role" = %3$L;
    SELECT is(EXISTS (SELECT 1 FROM matching_core.staff_profiles WHERE staff_id = %4$L),
              %7$L::boolean, 'SharedPoolRls case %9$s: masked profile visibility');
    SELECT is(pg_temp.oracle_reveal(%4$L, %5$L, %6$L),
              %8$L::boolean, 'SharedPoolRls case %9$s: contact reveal');
    RESET ROLE;
$$, principal_id, actor_id, role, staff_id, proposal_id, jit_id, expected_isolation_ok, expected_pii_reveal_ok, case_id)
FROM oracle_cases ORDER BY case_id
\gexec

SELECT * FROM finish();
ROLLBACK;
