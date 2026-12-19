-- =============================================================================
-- db/tests/rls_coverage_test.sql
-- Empirical Verification Suite for HorizonDB FORCE RLS Across All Schemas
-- Run with psql against a disposable database with migrations and seeds applied.
-- =============================================================================
\set ON_ERROR_STOP on
BEGIN;

CREATE OR REPLACE FUNCTION pg_temp.is(actual anyelement, expected anyelement, description text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    IF actual IS NOT DISTINCT FROM expected THEN
        RETURN format('ok - %s', description);
    ELSE
        RAISE EXCEPTION 'Assertion failed: % (expected %, got %)', description, expected, actual;
    END IF;
END;
$$;

-- 1. Verify 100% of public tenant-scoped tables (10 tables) enforce ENABLE + FORCE RLS
SELECT pg_temp.is(
    (SELECT count(*)::int FROM pg_class c
     JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname = 'public'
       AND c.relname IN (
           'staff_profiles', 'staff_pii_vault', 'pii_jit_tickets',
           'pii_velocity_buckets', 'pii_audit_ledger', 'job_orders',
           'operator_weight_profiles', 'matching_evaluations',
           'tenant_wasm_plugins', 'placement_contracts'
       )
       AND c.relrowsecurity = true
       AND c.relforcerowsecurity = true),
    10,
    'INV-TENANT-01: All 10 public tenant tables enforce ENABLE + FORCE ROW LEVEL SECURITY'
);

-- 2. Verify 100% of 5-schema tenant-scoped tables enforce ENABLE + FORCE RLS
CREATE FUNCTION pg_temp.horizon_force_rls_count() RETURNS int LANGUAGE sql AS $$
    SELECT count(*)::int FROM pg_class c
     JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE ((n.nspname = 'contract_finance' AND c.relname IN (
                'client_workplaces', 'staff_org_unit_tenures', 'individual_dispatch_contracts',
                'employment_contracts', 'ar_receivable_ledger', 'ap_payroll_obligations',
                'reconciliation_quarantine', 'staff_indefinite_employment_verifications'
            ))
        OR (n.nspname = 'matching_core' AND c.relname IN (
                'staff_profiles', 'job_orders', 'job_order_ai_staging',
                'staff_ai_staging', 'match_proposals', 'durable_workflow_instances'
            ))
        OR (n.nspname = 'pii_vault' AND c.relname IN (
                'staff_pii_identities', 'pii_access_audit_ledger', 'staff_reveal_authorizations',
                'pii_audit_chain_serializers'
            )))
       AND c.relrowsecurity = true
       AND c.relforcerowsecurity = true;
$$;
SELECT pg_temp.is(
    pg_temp.horizon_force_rls_count(),
    18,
    'INV-TENANT-01: All 18 HorizonDB 5-schema tenant tables enforce ENABLE + FORCE ROW LEVEL SECURITY'
);

SAVEPOINT missing_force;
ALTER TABLE matching_core.durable_workflow_instances NO FORCE ROW LEVEL SECURITY;
SELECT pg_temp.is(pg_temp.horizon_force_rls_count(), 17, 'Missing FORCE RLS is detected');
ROLLBACK TO SAVEPOINT missing_force;

-- Create a non-superuser application role (NOBYPASSRLS) so PostgreSQL enforces RLS policies
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'staffmatch_rls_verifier') THEN
        CREATE ROLE staffmatch_rls_verifier NOLOGIN NOSUPERUSER NOBYPASSRLS;
    END IF;
END
$$;

GRANT USAGE ON SCHEMA public, saas_control, industry_master, contract_finance, matching_core, pii_vault TO staffmatch_rls_verifier;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public, contract_finance, matching_core, pii_vault TO staffmatch_rls_verifier;

SET LOCAL ROLE staffmatch_rls_verifier;

-- Populate the rows used by the denial checks and verify the same role can see
-- and modify them in the owning tenant. The final rollback removes all fixtures.
SELECT set_config('app.current_tenant_id', '22222222-2222-2222-2222-222222222222', true);
SELECT set_config('app.current_role', 'Operator', true);

INSERT INTO public.staff_profiles (
    tenant_id, staff_id, display_code, masked_name, masked_phone, prefecture_code,
    municipality_code, nearest_station_code, job_category_code, hourly_wage_expectation
) VALUES (
    '22222222-2222-2222-2222-222222222222', '10000000-0000-0000-0000-000000001001',
    'RLS-STAFF-B', 'Fixture', '***', '13', '13101', 'ST-TOKYO', 'ISCO-2512', 1500
);
INSERT INTO public.job_orders (
    tenant_id, job_id, client_company_name, title, prefecture_code,
    municipality_code, nearest_station_code, job_category_code, offered_hourly_wage
) VALUES (
    '22222222-2222-2222-2222-222222222222', '30000000-0000-0000-0000-000000003001',
    'RLS fixture', 'RLS order B', '13', '13101', 'ST-TOKYO', 'ISCO-2512', 1500
);
INSERT INTO matching_core.staff_profiles (
    tenant_id, staff_id, branch_id, display_code, masked_name, nearest_station_cd, desired_min_wage
) VALUES (
    '22222222-2222-2222-2222-222222222222', '10000000-0000-0000-0000-000000001001',
    'b0000000-0000-0000-0000-000000000002', 'RLS-STAFF-B', 'Fixture', 'ST-TOKYO', 1500
);
INSERT INTO matching_core.job_orders (
    tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title,
    work_station_cd, occupation_cd, min_pay_rate, max_pay_rate, bill_rate, start_date, end_date, contract_days
) VALUES (
    '22222222-2222-2222-2222-222222222222', '30000000-0000-0000-0000-000000003001',
    'b0000000-0000-0000-0000-000000000002', gen_random_uuid(), gen_random_uuid(),
    'RLS-JOB-B', 'RLS order B', 'ST-TOKYO', 'ISCO-2512', 1500, 1600, 2000, CURRENT_DATE, CURRENT_DATE + 31, 32
);

SELECT pg_temp.is(EXISTS (
    SELECT 1 FROM public.staff_profiles
     WHERE tenant_id = '22222222-2222-2222-2222-222222222222' AND staff_id = '10000000-0000-0000-0000-000000001001'
), true, 'Tenant B can see its public staff fixture');
SELECT pg_temp.is(EXISTS (
    SELECT 1 FROM public.job_orders
     WHERE tenant_id = '22222222-2222-2222-2222-222222222222' AND job_id = '30000000-0000-0000-0000-000000003001'
), true, 'Tenant B can see its public order fixture');
SELECT pg_temp.is(EXISTS (
    SELECT 1 FROM matching_core.staff_profiles
     WHERE tenant_id = '22222222-2222-2222-2222-222222222222' AND staff_id = '10000000-0000-0000-0000-000000001001'
), true, 'Tenant B can see its matching staff fixture');
SELECT pg_temp.is(EXISTS (
    SELECT 1 FROM matching_core.job_orders
     WHERE tenant_id = '22222222-2222-2222-2222-222222222222' AND order_id = '30000000-0000-0000-0000-000000003001'
), true, 'Tenant B can see its matching order fixture');

SAVEPOINT own_writes;
INSERT INTO matching_core.match_proposals (tenant_id, order_id, staff_id, base_score_bp, final_score_bp)
VALUES (
    '22222222-2222-2222-2222-222222222222', '30000000-0000-0000-0000-000000003001',
    '10000000-0000-0000-0000-000000001001', 8000, 8000
);
WITH updated AS (
    UPDATE matching_core.job_orders SET title = 'Updated fixture'
     WHERE tenant_id = '22222222-2222-2222-2222-222222222222' AND order_id = '30000000-0000-0000-0000-000000003001'
    RETURNING 1
)
SELECT pg_temp.is((SELECT count(*) FROM updated), 1::bigint, 'Tenant B can update its order fixture');
DELETE FROM matching_core.match_proposals
 WHERE tenant_id = '22222222-2222-2222-2222-222222222222'
   AND order_id = '30000000-0000-0000-0000-000000003001';
WITH deleted AS (
    DELETE FROM matching_core.job_orders
     WHERE tenant_id = '22222222-2222-2222-2222-222222222222' AND order_id = '30000000-0000-0000-0000-000000003001'
    RETURNING 1
)
SELECT pg_temp.is((SELECT count(*) FROM deleted), 1::bigint, 'Tenant B can delete its order fixture');
ROLLBACK TO SAVEPOINT own_writes;

SELECT set_config('app.current_tenant_id', '11111111-1111-1111-1111-111111111111', true);
INSERT INTO public.staff_profiles (
    tenant_id, staff_id, display_code, masked_name, masked_phone, prefecture_code,
    municipality_code, nearest_station_code, job_category_code, hourly_wage_expectation
) VALUES (
    '11111111-1111-1111-1111-111111111111', '10000000-0000-0000-0000-000000001002',
    'RLS-STAFF-A', 'Fixture', '***', '13', '13101', 'ST-TOKYO', 'ISCO-2512', 1500
);
INSERT INTO public.staff_pii_vault (
    tenant_id, staff_id, encrypted_full_name, encrypted_phone, encrypted_email, encrypted_address, dek_key_vault_version
) VALUES (
    '11111111-1111-1111-1111-111111111111', '10000000-0000-0000-0000-000000001002',
    '\x01', '\x01', '\x01', '\x01', 'rls-test'
);
INSERT INTO contract_finance.individual_dispatch_contracts (
    tenant_id, contract_id, workplace_id, org_unit_id, order_id, statutory_16_items_json,
    start_date, end_date, hourly_bill_rate_yen, overtime_bill_rate_yen, contract_status
) VALUES (
    '11111111-1111-1111-1111-111111111111', '50000000-0000-0000-0000-000000005001',
    'f0000000-0000-0000-0000-000000000101', 'e0000000-0000-0000-0000-000000000101',
    'cccccccc-0001-0001-0001-000000000001', '{}', CURRENT_DATE, CURRENT_DATE + 31, 2000, 2500, 'draft'
);
SELECT pg_temp.is(EXISTS (
    SELECT 1 FROM contract_finance.individual_dispatch_contracts
     WHERE tenant_id = '11111111-1111-1111-1111-111111111111' AND contract_id = '50000000-0000-0000-0000-000000005001'
), true, 'Tenant A can see its dispatch contract fixture');
SELECT pg_temp.is(EXISTS (
    SELECT 1 FROM public.staff_pii_vault
     WHERE tenant_id = '11111111-1111-1111-1111-111111111111' AND staff_id = '10000000-0000-0000-0000-000000001002'
), true, 'Operator can see the public PII fixture');
SELECT pg_temp.is(EXISTS (
    SELECT 1 FROM pii_vault.staff_pii_identities
     WHERE tenant_id = '11111111-1111-1111-1111-111111111111' AND staff_id = 'aaaaaaaa-0001-0001-0001-000000000001'
), true, 'Operator can see the seeded PII identity');

-- 3. Fail-closed verification when app.current_tenant_id is unset
RESET app.current_tenant_id;
SELECT pg_temp.is(
    (SELECT count(*)::int FROM matching_core.staff_profiles),
    0,
    'INV-TENANT-01: Unset app.current_tenant_id fails closed with 0 rows in matching_core.staff_profiles'
);

SELECT pg_temp.is(
    (SELECT count(*)::int FROM contract_finance.individual_dispatch_contracts),
    0,
    'INV-TENANT-01: Unset app.current_tenant_id fails closed with 0 rows in contract_finance.individual_dispatch_contracts'
);

-- 4. Verify Cross-Tenant Zero Leakage under Tenant A context
SELECT set_config('app.current_tenant_id', '11111111-1111-1111-1111-111111111111', true);
SELECT set_config('app.current_role', 'Operator', true);

SELECT pg_temp.is(
    (SELECT count(*)::int FROM public.staff_profiles WHERE tenant_id = '22222222-2222-2222-2222-222222222222'),
    0,
    'INV-TENANT-01: Tenant A session observes 0 rows from Tenant B in public.staff_profiles'
);

SELECT pg_temp.is(
    (SELECT count(*)::int FROM public.job_orders WHERE tenant_id = '22222222-2222-2222-2222-222222222222'),
    0,
    'INV-TENANT-01: Tenant A session observes 0 rows from Tenant B in public.job_orders'
);

SELECT pg_temp.is(
    (SELECT count(*)::int FROM matching_core.staff_profiles WHERE tenant_id = '22222222-2222-2222-2222-222222222222'),
    0,
    'INV-TENANT-01: Tenant A session observes 0 rows from Tenant B in matching_core.staff_profiles'
);

SELECT pg_temp.is(
    (SELECT count(*)::int FROM matching_core.job_orders WHERE tenant_id = '22222222-2222-2222-2222-222222222222'),
    0,
    'INV-TENANT-01: Tenant A session observes 0 rows from Tenant B in matching_core.job_orders'
);

-- 5. Verify Cross-Tenant UPDATE and DELETE affect 0 rows and Cross-Tenant INSERT is rejected (SQLSTATE 42501)
DO $$
DECLARE
    v_updated int;
    v_deleted int;
    v_insert_blocked boolean := false;
BEGIN
    UPDATE matching_core.job_orders
       SET title = 'ILLEGAL_CROSS_TENANT_MUTATION'
     WHERE tenant_id = '22222222-2222-2222-2222-222222222222'
       AND order_id = '30000000-0000-0000-0000-000000003001';
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    IF v_updated <> 0 THEN
        RAISE EXCEPTION 'Cross-tenant UPDATE affected % rows!', v_updated;
    END IF;

    DELETE FROM matching_core.job_orders
     WHERE tenant_id = '22222222-2222-2222-2222-222222222222'
       AND order_id = '30000000-0000-0000-0000-000000003001';
    GET DIAGNOSTICS v_deleted = ROW_COUNT;
    IF v_deleted <> 0 THEN
        RAISE EXCEPTION 'Cross-tenant DELETE affected % rows!', v_deleted;
    END IF;

    BEGIN
        INSERT INTO matching_core.match_proposals (
            tenant_id, order_id, staff_id, base_score_bp, final_score_bp
        ) VALUES (
            '22222222-2222-2222-2222-222222222222'::uuid,
            '30000000-0000-0000-0000-000000003001'::uuid,
            '10000000-0000-0000-0000-000000001001'::uuid,
            8000,
            8000
        );
    EXCEPTION WHEN insufficient_privilege THEN
        v_insert_blocked := true;
    END;

    IF NOT v_insert_blocked THEN
        RAISE EXCEPTION 'Cross-tenant INSERT into matching_core.match_proposals was not blocked by RLS!';
    END IF;
END
$$;

\echo ok - INV-TENANT-01: Cross-tenant INSERT, UPDATE, and DELETE blocked by RLS

-- 6. Verify SecurityAdmin cannot read staff_pii_vault or pii_vault.staff_pii_identities even within same tenant
SELECT set_config('app.current_role', 'SecurityAdmin', true);
SELECT pg_temp.is(
    (SELECT count(*)::int FROM public.staff_pii_vault WHERE tenant_id = '11111111-1111-1111-1111-111111111111'),
    0,
    'INV-PII-02: SecurityAdmin role observes 0 rows in public.staff_pii_vault (SoD enforcement)'
);

SELECT pg_temp.is(
    (SELECT count(*)::int FROM pii_vault.staff_pii_identities WHERE tenant_id = '11111111-1111-1111-1111-111111111111'),
    0,
    'INV-PII-02: SecurityAdmin role observes 0 rows in pii_vault.staff_pii_identities (SoD enforcement)'
);

-- 7. Verify the canonical analytics role and its legacy alias cannot read PII.
SELECT set_config('app.current_role', 'FabricAnalyticsReader', true);
SELECT pg_temp.is(
    (SELECT count(*)::int FROM public.staff_pii_vault WHERE tenant_id = '11111111-1111-1111-1111-111111111111'),
    0,
    'INV-PII-02: FabricAnalyticsReader observes 0 rows in public.staff_pii_vault'
);
SELECT pg_temp.is(
    (SELECT count(*)::int FROM pii_vault.staff_pii_identities WHERE tenant_id = '11111111-1111-1111-1111-111111111111'),
    0,
    'INV-PII-02: FabricAnalyticsReader observes 0 rows in pii_vault.staff_pii_identities'
);
SELECT set_config('app.current_role', 'Viewer', true);
SELECT pg_temp.is(
    (SELECT count(*)::int FROM public.staff_pii_vault WHERE tenant_id = '11111111-1111-1111-1111-111111111111'),
    0,
    'INV-PII-02: Legacy Viewer role observes 0 rows in public.staff_pii_vault'
);

ROLLBACK;
\echo RLS catalog and behavioral assertions passed
