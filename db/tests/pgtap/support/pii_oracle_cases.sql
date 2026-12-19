\set tenant_1 '11111111-1111-1111-1111-111111111111'
\set tenant_2 '22222222-2222-2222-2222-222222222222'
\set branch 'b0000000-0000-0000-0000-000000000001'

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
FROM oracle_inputs v
JOIN oracle_tenants p ON p.tenant_no = v.principal_tenant
JOIN oracle_tenants r ON r.tenant_no = v.resource_tenant;
ALTER TABLE oracle_cases
    ADD PRIMARY KEY (case_id),
    ALTER COLUMN used_15m SET NOT NULL,
    ALTER COLUMN used_24h SET NOT NULL,
    ADD CHECK (used_15m BETWEEN 0 AND used_24h);
