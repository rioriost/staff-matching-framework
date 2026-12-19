-- Synthetic TLS fixtures used only by the generation oracle.
INSERT INTO saas_control.tenants (tenant_id, tenant_slug, company_legal_name, dispatch_license_no,
    license_valid_until, plan_tier, status)
SELECT ('fb000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid,
    'stamp-generation-fixture-' || n, 'Synthetic tenant', 'Fixture',
    DATE '2099-01-01', 'standard', 'active'
FROM generate_series(1, 4) AS fixture(n);

INSERT INTO saas_control.tenant_placements (tenant_id, isolation_mode, horizondb_writer_host,
    horizondb_reader_host, horizondb_database_name, blob_account_url, blob_container_prefix,
    servicebus_namespace, keyvault_key_uri, entra_uami_client_id)
SELECT t.tenant_id, 'shared_rls', 'writer.invalid', 'reader.invalid', 'fixture',
    'https://blob.invalid', t.tenant_slug, 'bus.invalid', 'https://key.invalid', t.tenant_id
FROM saas_control.tenants t
WHERE t.tenant_slug LIKE 'stamp-generation-fixture-%' AND t.tenant_slug <> 'stamp-generation-fixture-4';

UPDATE saas_control.tenant_placements SET horizondb_writer_host = 'replacement.invalid'
WHERE tenant_id = 'fb000000-0000-0000-0000-000000000002';
UPDATE saas_control.tenant_placements SET isolation_mode = 'deployment_stamp'
WHERE tenant_id = 'fb000000-0000-0000-0000-000000000003';

INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids)
SELECT tenant_id, 'fb000001-0000-0000-0000-000000000001', 'fb000001-0000-0000-0000-000000000001',
    'tenant_operator', ARRAY['fb000003-0000-0000-0000-000000000001'::uuid]
FROM saas_control.tenants WHERE tenant_slug LIKE 'stamp-generation-fixture-%';

INSERT INTO matching_core.job_orders (tenant_id, order_id, branch_id, client_id, org_unit_id, job_code,
    title, work_station_cd, occupation_cd, min_pay_rate, max_pay_rate, bill_rate, start_date, end_date, contract_days)
SELECT tenant_id, 'fb000002-0000-0000-0000-000000000001', 'fb000003-0000-0000-0000-000000000001',
    tenant_id, tenant_id, 'STAMP-TEST', 'Synthetic job', 'ST-TOKYO', 'ISCO-2512',
    1500, 1600, 2000, DATE '2099-01-01', DATE '2099-02-01', 32
FROM saas_control.tenants WHERE tenant_slug LIKE 'stamp-generation-fixture-%';
