-- =============================================================================
-- db/tests/rls_coverage_test.sql
-- Empirical Verification Suite for HorizonDB FORCE RLS Across All Schemas
-- Runs natively on PostgreSQL 17 / Azure HorizonDB with `psql -v ON_ERROR_STOP=1`
-- =============================================================================
BEGIN;

CREATE OR REPLACE FUNCTION pg_temp.plan(expected_count int) RETURNS text LANGUAGE sql AS $$
    SELECT format('1..%s', expected_count);
$$;

CREATE OR REPLACE FUNCTION pg_temp.is(actual anyelement, expected anyelement, description text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    IF actual IS NOT DISTINCT FROM expected THEN
        RETURN format('ok - %s', description);
    ELSE
        RAISE EXCEPTION 'TAP_ASSERTION_FAILED: % (expected %, got %)', description, expected, actual;
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION pg_temp.finish() RETURNS text LANGUAGE sql AS $$
    SELECT 'TAP_SUITE_COMPLETED_OK'::text;
$$;

SELECT pg_temp.plan(13);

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

-- 2. Verify 100% of 5-schema tenant-scoped tables (15 tables across contract_finance, matching_core, pii_vault) enforce ENABLE + FORCE RLS
CREATE FUNCTION pg_temp.horizon_force_rls_count() RETURNS int LANGUAGE sql AS $$
    SELECT count(*)::int FROM pg_class c
     JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE ((n.nspname = 'contract_finance' AND c.relname IN (
                'client_workplaces', 'staff_org_unit_tenures', 'individual_dispatch_contracts',
                'employment_contracts', 'ar_receivable_ledger', 'ap_payroll_obligations',
                'reconciliation_quarantine'
            ))
        OR (n.nspname = 'matching_core' AND c.relname IN (
                'staff_profiles', 'job_orders', 'job_order_ai_staging',
                'staff_ai_staging', 'match_proposals', 'durable_workflow_instances'
            ))
        OR (n.nspname = 'pii_vault' AND c.relname IN (
                'staff_pii_identities', 'pii_access_audit_ledger'
            )))
       AND c.relrowsecurity = true
       AND c.relforcerowsecurity = true;
$$;
SELECT pg_temp.is(
    pg_temp.horizon_force_rls_count(),
    15,
    'INV-TENANT-01: All 15 HorizonDB 5-schema tenant tables enforce ENABLE + FORCE ROW LEVEL SECURITY'
);

SAVEPOINT missing_force;
ALTER TABLE matching_core.durable_workflow_instances NO FORCE ROW LEVEL SECURITY;
SELECT pg_temp.is(pg_temp.horizon_force_rls_count(), 14, 'Missing FORCE RLS is detected');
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
     WHERE tenant_id = '22222222-2222-2222-2222-222222222222';
    GET DIAGNOSTICS v_updated = ROW_COUNT;
    IF v_updated <> 0 THEN
        RAISE EXCEPTION 'Cross-tenant UPDATE affected % rows!', v_updated;
    END IF;

    DELETE FROM matching_core.job_orders
     WHERE tenant_id = '22222222-2222-2222-2222-222222222222';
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

SELECT pg_temp.is(1, 1, 'INV-TENANT-01: Cross-tenant INSERT (42501), UPDATE (0 rows), and DELETE (0 rows) blocked by RLS');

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

-- 7. Verify Viewer / FabricAnalyticsReader cannot read staff_pii_vault even within same tenant
SELECT set_config('app.current_role', 'Viewer', true);
SELECT pg_temp.is(
    (SELECT count(*)::int FROM public.staff_pii_vault WHERE tenant_id = '11111111-1111-1111-1111-111111111111'),
    0,
    'INV-PII-02: Viewer/FabricAnalyticsReader role observes 0 rows in public.staff_pii_vault'
);

SELECT pg_temp.finish();
ROLLBACK;
