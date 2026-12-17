-- Disposable PostgreSQL fixture only, after migrations and seeds.
REVOKE EXECUTE ON FUNCTION matching_core.verified_dispatch_edges(uuid, uuid, uuid, uuid[]) FROM PUBLIC;
CREATE ROLE staffmatch_runtime LOGIN NOSUPERUSER NOBYPASSRLS PASSWORD :'runtime_password';
\set runtime_role staffmatch_runtime
\ir ../grants/production_runtime.sql

CREATE ROLE staffmatch_runtime_missing_grant LOGIN NOSUPERUSER NOBYPASSRLS PASSWORD :'runtime_password';
\set runtime_role staffmatch_runtime_missing_grant
\ir ../grants/production_runtime.sql
REVOKE SELECT ON matching_core.staff_ai_staging FROM staffmatch_runtime_missing_grant;

INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids)
VALUES ('11111111-1111-1111-1111-111111111111', '00000000-0000-0000-0000-000000000099',
        '00000000-0000-0000-0000-000000000099', 'tenant_operator',
        ARRAY['b0000000-0000-0000-0000-000000000001']::uuid[]);

UPDATE matching_core.job_orders
SET start_date = '2026-10-10', workplace_id = 'f0000000-0000-0000-0000-000000000101',
    dispatch_permitted = true, minimum_shift_rest_hours = 11
WHERE order_id = 'cccccccc-0001-0001-0001-000000000001';

UPDATE matching_core.job_orders
SET branch_id = 'b0000000-0000-0000-0000-000000000002'
WHERE order_id = 'cccccccc-0001-0001-0001-000000000002';
