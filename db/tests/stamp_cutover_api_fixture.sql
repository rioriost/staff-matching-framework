-- Disposable source and target used by the production TLS routing oracle.
INSERT INTO saas_control.tenant_user_roles
    (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids)
SELECT tenant_id, '00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000001',
    'tenant_operator', array_agg(DISTINCT branch_id)
FROM matching_core.job_orders
GROUP BY tenant_id;
