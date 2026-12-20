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
       'candidate_offer_call', statement_timestamp() - CASE
           WHEN event_no <= c.used_15m THEN interval '1 minute'
           WHEN event_no <= c.used_24h THEN interval '1 hour'
           ELSE interval '25 hours'
       END
FROM oracle_cases c
JOIN oracle_tenants t ON t.tenant_id = c.principal_id
CROSS JOIN LATERAL generate_series(1, c.used_24h + c.is_quota_case::integer) AS events(event_no);

-- Autovacuum cannot see the history loaded in this transaction.
ANALYZE pii_vault.pii_access_audit_ledger;

SELECT is(count(*), 0::bigint, 'Each actor starts at the exact oracle count in each rolling window')
FROM oracle_cases c
CROSS JOIN LATERAL (
    SELECT count(*) FILTER (WHERE revealed_at >= statement_timestamp() - interval '15 minutes') AS used_15m,
           count(*) AS used_24h
    FROM pii_vault.pii_access_audit_ledger
    WHERE tenant_id = c.principal_id AND operator_id = c.actor_id
      AND revealed_at >= statement_timestamp() - interval '24 hours'
) AS history
WHERE history.used_15m <> c.used_15m OR history.used_24h <> c.used_24h;

CREATE ROLE staffmatch_pgtap_pii_oracle NOLOGIN NOSUPERUSER NOBYPASSRLS;
GRANT USAGE ON SCHEMA public, matching_core, pii_vault TO staffmatch_pgtap_pii_oracle;
GRANT SELECT ON matching_core.staff_profiles TO staffmatch_pgtap_pii_oracle;
GRANT EXECUTE ON FUNCTION pii_vault.reveal_staff_contact(uuid, uuid, text, uuid) TO staffmatch_pgtap_pii_oracle;
SET LOCAL app.branch_id = :'branch';

SET LOCAL ROLE staffmatch_pgtap_pii_oracle;
SELECT ok(row_security_active('matching_core.staff_profiles'), 'The oracle role is subject to profile RLS');
RESET ROLE;
