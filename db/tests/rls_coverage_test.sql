-- =============================================================================
-- db/tests/rls_coverage_test.sql
-- pgTAP Empirical Verification Suite for HorizonDB FORCE RLS & PII Reveal Guard
-- =============================================================================
BEGIN;
SELECT plan(12);

-- 1. Verify 100% of tenant-scoped tables have both relrowsecurity=true and relforcerowsecurity=true
SELECT is(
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
    'INV-TENANT-01: All 10 tenant tables must enforce ENABLE + FORCE ROW LEVEL SECURITY'
);

-- 2. Verify Cross-Tenant Zero Leakage under Tenant A context
SET LOCAL app.current_tenant_id = '11111111-1111-1111-1111-111111111111';
SET LOCAL app.current_role = 'Operator';

SELECT is(
    (SELECT count(*)::int FROM staff_profiles WHERE tenant_id = '22222222-2222-2222-2222-222222222222'),
    0,
    'INV-TENANT-01: Tenant A session must observe 0 rows from Tenant B in staff_profiles'
);

SELECT is(
    (SELECT count(*)::int FROM job_orders WHERE tenant_id = '22222222-2222-2222-2222-222222222222'),
    0,
    'INV-TENANT-01: Tenant A session must observe 0 rows from Tenant B in job_orders'
);

-- 3. Verify SecurityAdmin cannot read staff_pii_vault even within same tenant
SET LOCAL app.current_role = 'SecurityAdmin';
SELECT is(
    (SELECT count(*)::int FROM staff_pii_vault WHERE tenant_id = '11111111-1111-1111-1111-111111111111'),
    0,
    'INV-PII-02: SecurityAdmin role must observe 0 rows in staff_pii_vault'
);

-- 4. Verify Viewer cannot read staff_pii_vault even within same tenant
SET LOCAL app.current_role = 'Viewer';
SELECT is(
    (SELECT count(*)::int FROM staff_pii_vault WHERE tenant_id = '11111111-1111-1111-1111-111111111111'),
    0,
    'INV-PII-02: Viewer role must observe 0 rows in staff_pii_vault'
);

SELECT * FROM finish();
ROLLBACK;
