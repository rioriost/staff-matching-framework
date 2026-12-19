\set tenant_1 '11111111-1111-1111-1111-111111111111'
\set tenant_2 '22222222-2222-2222-2222-222222222222'
\set branch 'b0000000-0000-0000-0000-000000000001'
\set oracle `jq -ce '{pii_vectors_count, pii_vectors}' contracts/lean-oracle-vectors.json`

BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT plan(1291);

CREATE TEMP TABLE oracle_vectors AS
SELECT * FROM jsonb_to_recordset(:'oracle'::jsonb -> 'pii_vectors') AS v(
    case_id integer, mode text, principal_tenant integer, principal_stamp integer,
    resource_tenant integer, resource_stamp integer, role text, consent boolean, jit_ticket boolean,
    velocity_tokens integer, expected_isolation_ok boolean, expected_pii_reveal_ok boolean
);
SELECT is(count(*), (:'oracle'::jsonb ->> 'pii_vectors_count')::bigint, 'PII vector count matches the oracle manifest')
FROM oracle_vectors;
SELECT results_eq(
    $$SELECT mode, count(*) FROM oracle_vectors GROUP BY mode ORDER BY mode$$,
    $$VALUES ('DeploymentStamp', 1280::bigint), ('SharedPoolRls', 640::bigint)$$,
    'The oracle contains 640 SharedPoolRls vectors and 1280 DeploymentStamp vectors (not run here)'
);

CREATE TEMP TABLE oracle_tenants AS
SELECT tenant_no, tenant_id, md5('tap-oracle-staff-' || tenant_no)::uuid AS staff_id,
       md5('tap-oracle-order-' || tenant_no)::uuid AS order_id,
       md5('tap-oracle-history-' || tenant_no)::uuid AS history_proposal_id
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
ALTER TABLE oracle_cases
    ADD PRIMARY KEY (case_id),
    ALTER COLUMN velocity_tokens SET NOT NULL,
    ADD CHECK (velocity_tokens BETWEEN 0 AND 15);
SELECT is(count(*), 640::bigint, 'All SharedPoolRls vectors have runnable fixtures') FROM oracle_cases;
SELECT results_eq(
    $$SELECT velocity_tokens, count(DISTINCT (principal_tenant, resource_tenant, role, consent, jit_ticket))
      FROM oracle_cases GROUP BY velocity_tokens ORDER BY velocity_tokens$$,
    $$SELECT balance, 40::bigint FROM generate_series(0, 15) AS s(balance)$$,
    'Each exact balance has 40 distinct SharedPoolRls inputs without counting stamps'
);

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
SELECT resource_id, proposal_id, order_id, staff_id, 8000, 8500 FROM oracle_cases
UNION ALL
SELECT tenant_id, history_proposal_id, order_id, staff_id, 8000, 8500 FROM oracle_tenants;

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

-- Historical operator reveals belong to the caller's own tenant even for cross-tenant probes.
INSERT INTO pii_vault.pii_access_audit_ledger
    (tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code, revealed_at)
SELECT c.principal_id, c.actor_id, 'Operator', t.staff_id, t.history_proposal_id,
       'candidate_offer_call', statement_timestamp() - interval '1 minute'
FROM oracle_cases c
JOIN oracle_tenants t ON t.tenant_id = c.principal_id
CROSS JOIN LATERAL generate_series(1, 15 - c.velocity_tokens);

SELECT is(count(*), 0::bigint, 'Each actor starts at the exact oracle balance with daily headroom')
FROM oracle_cases c
CROSS JOIN LATERAL (
    SELECT count(*) FILTER (WHERE revealed_at >= statement_timestamp() - interval '15 minutes') AS used_15m,
           count(*) AS used_24h
    FROM pii_vault.pii_access_audit_ledger
    WHERE tenant_id = c.principal_id AND operator_id = c.actor_id
      AND revealed_at >= statement_timestamp() - interval '24 hours'
) AS history
WHERE history.used_15m <> 15 - c.velocity_tokens OR history.used_24h >= 60;

CREATE FUNCTION pg_temp.oracle_reveal(staff uuid, proposal uuid, jit uuid)
RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    quota integer;
BEGIN
    SELECT remaining_15m_quota INTO STRICT quota
    FROM pii_vault.reveal_staff_contact(staff, proposal, 'candidate_offer_call', jit);
    IF quota IS NULL THEN
        RAISE EXCEPTION 'Oracle reveal returned a contact without a quota balance';
    END IF;
    RETURN quota;
EXCEPTION WHEN SQLSTATE '42501' OR SQLSTATE '54000' THEN
    IF (SQLSTATE = '42501' AND (starts_with(SQLERRM, 'PII_ACCESS_DENIED:') OR starts_with(SQLERRM, 'PII_CONTEXT_INVALID:')))
       OR (SQLSTATE = '54000' AND starts_with(SQLERRM, 'PII_RATE_LIMIT_EXCEEDED:')) THEN
        RETURN NULL;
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
              %8$L::integer, 'SharedPoolRls case %9$s: contact denied or revealed with exact remaining quota');
    RESET ROLE;
$$, principal_id, actor_id, role, staff_id, proposal_id, jit_id, expected_isolation_ok,
    CASE WHEN expected_pii_reveal_ok THEN velocity_tokens - 1 END, case_id)
FROM oracle_cases ORDER BY case_id
\gexec

-- Supplemental histories reuse existing vectors. pii_reveal.sql already probes the Operator's daily boundary.
CREATE TEMP TABLE oracle_daily_cases AS
SELECT c.*, d.used_15m, d.used_24h
FROM (VALUES
    ('BranchManager', 13, 59),
    ('BranchManager', 13, 60),
    ('ComplianceOfficer', 7, 59),
    ('ComplianceOfficer', 7, 60)
) AS d(role, used_15m, used_24h)
JOIN oracle_cases c ON c.role = d.role AND c.principal_id = c.resource_id
    AND NOT c.consent AND c.jit_ticket
    AND c.velocity_tokens = least(15 - d.used_15m, 60 - d.used_24h);
SELECT is(count(*), 4::bigint, 'Four supplemental daily histories reuse shared-RLS Lean vectors')
FROM oracle_daily_cases;

-- Reset these fixture actors' short-window histories before testing the independent daily states.
DELETE FROM pii_vault.pii_access_audit_ledger a USING oracle_daily_cases c
WHERE a.tenant_id = c.principal_id AND a.operator_id = c.actor_id;
INSERT INTO pii_vault.pii_access_audit_ledger
    (tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code, revealed_at)
SELECT c.principal_id, c.actor_id, 'Operator', t.staff_id, t.history_proposal_id, 'candidate_offer_call',
       statement_timestamp() - CASE WHEN event_no <= c.used_15m THEN interval '1 minute'
           ELSE interval '1 hour' + (event_no - c.used_15m - 1) * interval '2 minutes' END
FROM oracle_daily_cases c
JOIN oracle_tenants t ON t.tenant_id = c.principal_id
CROSS JOIN LATERAL generate_series(1, c.used_24h) AS history(event_no);

SELECT is(count(*), 0::bigint, 'Daily history matches both window counts and leaves strictly less headroom')
FROM oracle_daily_cases c
CROSS JOIN LATERAL (
    SELECT count(*) FILTER (WHERE revealed_at >= statement_timestamp() - interval '15 minutes') AS used_15m,
           count(*) AS used_24h
    FROM pii_vault.pii_access_audit_ledger
    WHERE tenant_id = c.principal_id AND operator_id = c.actor_id
      AND revealed_at >= statement_timestamp() - interval '24 hours'
) AS history
WHERE history.used_15m <> c.used_15m OR history.used_24h <> c.used_24h
   OR 60 - history.used_24h >= 15 - history.used_15m;

WITH probes AS (
    SELECT c.*,
           format('SELECT remaining_15m_quota FROM pii_vault.reveal_staff_contact(%L, %L, %L, %L)',
                  staff_id, proposal_id, 'candidate_offer_call', jit_id) AS rpc,
           format('Daily history for %s (%s used in 15m, %s in 24h) matches Lean case %s (%s effective tokens)',
                  role, used_15m, used_24h, case_id, velocity_tokens) AS label
    FROM oracle_daily_cases c
)
SELECT format($$
    SET LOCAL ROLE staffmatch_pgtap_pii_oracle;
    SET LOCAL app.current_tenant_id = %1$L;
    SET LOCAL app.user_id = %2$L;
    SET LOCAL app."current_role" = %3$L;
    SELECT CASE WHEN %4$L::boolean
        THEN results_eq(%5$L, %6$L, %7$L)
        ELSE throws_ok(%5$L, '54000', 'PII_RATE_LIMIT_EXCEEDED: Reveal quota exceeded', %7$L)
    END;
    RESET ROLE;
$$, principal_id, actor_id, role, expected_pii_reveal_ok, rpc, format('VALUES (%s)', 14 - used_15m), label)
FROM probes ORDER BY role, used_24h
\gexec

SELECT * FROM finish();
ROLLBACK;
