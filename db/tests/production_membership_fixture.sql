-- Isolated tenants, actors and records used by the Lean/BFF differential test.
INSERT INTO saas_control.tenants (tenant_id, tenant_slug, company_legal_name, dispatch_license_no,
    license_valid_until, plan_tier, status)
SELECT ('fa000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid,
    'membership-fixture-' || n, 'Membership fixture', 'Fixture',
    DATE '2099-01-01', 'standard', lifecycle
FROM (VALUES (1, 'active'), (2, 'provisioning'), (3, 'migrating'), (4, 'suspended'),
    (5, 'active'), (6, 'active'), (7, 'active')) AS tenant(n, lifecycle);

INSERT INTO saas_control.tenant_placements (tenant_id, isolation_mode, horizondb_writer_host,
    horizondb_reader_host, horizondb_database_name, blob_account_url, blob_container_prefix,
    servicebus_namespace, keyvault_key_uri, entra_uami_client_id)
SELECT t.tenant_id,
    CASE WHEN t.tenant_slug = 'membership-fixture-5' THEN 'deployment_stamp' ELSE 'shared_rls' END,
    p.horizondb_writer_host, p.horizondb_reader_host, p.horizondb_database_name,
    p.blob_account_url, p.blob_container_prefix, p.servicebus_namespace, p.keyvault_key_uri, p.entra_uami_client_id
FROM saas_control.tenants t
CROSS JOIN saas_control.tenant_placements p
WHERE p.tenant_id = '11111111-1111-1111-1111-111111111111'
    AND t.tenant_slug LIKE 'membership-fixture-%' AND t.tenant_slug <> 'membership-fixture-6';

INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code,
    assigned_branch_ids, is_active)
SELECT t.tenant_id, actor.id, actor.id, role_code, branches::uuid[], n <> 6
FROM saas_control.tenants t
CROSS JOIN (VALUES
    (1, 'tenant_operator', '{fa000003-0000-0000-0000-000000000001}'),
    (2, 'tenant_branch_manager', '{fa000003-0000-0000-0000-000000000001}'),
    (3, 'tenant_finance', '{fa000003-0000-0000-0000-000000000001}'),
    (4, 'tenant_security_admin', '{fa000003-0000-0000-0000-000000000001}'),
    (5, 'tenant_analyst', '{fa000003-0000-0000-0000-000000000001}'),
    (6, 'tenant_operator', '{fa000003-0000-0000-0000-000000000001}'),
    (8, 'tenant_operator', '{}'),
    (9, 'tenant_operator', '{fa000003-0000-0000-0000-000000000001,fa000003-0000-0000-0000-000000000002}'),
    (10, 'tenant_operator', '{NULL,fa000003-0000-0000-0000-000000000002}'),
    (11, 'tenant_operator', '{fa000003-0000-0000-0000-000000000001}')
) AS member(n, role_code, branches)
CROSS JOIN LATERAL (SELECT ('fa000001-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid AS id) actor
WHERE (n <= 5 AND t.tenant_slug LIKE 'membership-fixture-%')
    OR (n BETWEEN 6 AND 10 AND t.tenant_slug = 'membership-fixture-1')
    OR (n = 11 AND t.tenant_slug = 'membership-fixture-7');

-- Reuse both resource IDs across the two active shared tenants.
INSERT INTO matching_core.job_orders (tenant_id, order_id, branch_id, client_id, org_unit_id,
    job_code, title, work_station_cd, occupation_cd, min_pay_rate, max_pay_rate, bill_rate,
    start_date, end_date, contract_days)
SELECT t.tenant_id, ('fa000002-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid,
    ('fa000003-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid,
    o.client_id, o.org_unit_id, 'MEMBERSHIP-JOB-' || n, 'Membership fixture',
    o.work_station_cd, o.occupation_cd, o.min_pay_rate, o.max_pay_rate, o.bill_rate,
    o.start_date, o.end_date, o.contract_days
FROM saas_control.tenants t
CROSS JOIN generate_series(1, 2) AS branch(n)
CROSS JOIN matching_core.job_orders o
WHERE t.tenant_slug IN ('membership-fixture-1', 'membership-fixture-7')
    AND o.tenant_id = '11111111-1111-1111-1111-111111111111'
    AND o.order_id = 'cccccccc-0001-0001-0001-000000000001';

INSERT INTO matching_core.staff_profiles (tenant_id, staff_id, branch_id, display_code, masked_name,
    nearest_station_cd, desired_min_wage)
SELECT t.tenant_id, ('fa000002-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid,
    ('fa000003-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid,
    'MEMBERSHIP-STAFF-' || n, 'Membership fixture', s.nearest_station_cd, s.desired_min_wage
FROM saas_control.tenants t
CROSS JOIN generate_series(1, 2) AS branch(n)
CROSS JOIN matching_core.staff_profiles s
WHERE t.tenant_slug IN ('membership-fixture-1', 'membership-fixture-7')
    AND s.tenant_id = '11111111-1111-1111-1111-111111111111'
    AND s.staff_id = 'aaaaaaaa-0001-0001-0001-000000000001';
