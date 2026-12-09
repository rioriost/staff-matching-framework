-- =============================================================================
-- 004_plugin_and_audit.sql
-- Tenant Wasm Component Model Registry & Placement Contracts (AR/AP)
-- =============================================================================

CREATE TABLE IF NOT EXISTS tenant_wasm_plugins (
    plugin_id               TEXT NOT NULL,
    tenant_id               UUID NOT NULL REFERENCES saas_tenants(tenant_id) ON DELETE CASCADE,
    plugin_name             TEXT NOT NULL,
    version                 TEXT NOT NULL,
    wit_world               TEXT NOT NULL DEFAULT 'staffmatch:extensibility/tenant-extension@1.0.0',
    hook_point              TEXT NOT NULL CHECK (hook_point IN ('scoring-hook', 'compliance-hook', 'both')),
    max_fuel                INTEGER NOT NULL DEFAULT 500000 CHECK (max_fuel <= 2000000),
    max_memory_mb           INTEGER NOT NULL DEFAULT 16 CHECK (max_memory_mb <= 64),
    cosign_signature_sha256 TEXT NOT NULL,
    enabled                 BOOLEAN NOT NULL DEFAULT TRUE,
    created_at              TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (tenant_id, plugin_id)
);

CREATE TABLE IF NOT EXISTS placement_contracts (
    contract_id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id               UUID NOT NULL REFERENCES saas_tenants(tenant_id) ON DELETE CASCADE,
    staff_id                UUID NOT NULL REFERENCES staff_profiles(staff_id),
    job_id                  UUID NOT NULL REFERENCES job_orders(job_id),
    operator_id             TEXT NOT NULL,
    billing_hourly_rate_yen INTEGER NOT NULL,
    payout_hourly_wage_yen  INTEGER NOT NULL,
    margin_rate_bp          INTEGER NOT NULL,
    start_date              DATE NOT NULL,
    end_date                DATE NOT NULL,
    status                  TEXT NOT NULL DEFAULT 'Active',
    created_at              TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE tenant_wasm_plugins ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenant_wasm_plugins FORCE ROW LEVEL SECURITY;

ALTER TABLE placement_contracts ENABLE ROW LEVEL SECURITY;
ALTER TABLE placement_contracts FORCE ROW LEVEL SECURITY;

CREATE POLICY tenant_isolation_wasm_plugins ON tenant_wasm_plugins
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

CREATE POLICY tenant_isolation_placement_contracts ON placement_contracts
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);
