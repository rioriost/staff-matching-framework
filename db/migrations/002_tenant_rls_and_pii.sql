-- =============================================================================
-- 002_tenant_rls_and_pii.sql
-- Multi-Tenant Operational Tables, FORCE ROW LEVEL SECURITY, PII Vault &
-- Controlled Reveal Function (INV-TENANT-01 & INV-PII-02)
-- =============================================================================

CREATE TABLE IF NOT EXISTS staff_profiles (
    staff_id                UUID PRIMARY KEY,
    tenant_id               UUID NOT NULL REFERENCES saas_tenants(tenant_id) ON DELETE CASCADE,
    stamp_id                INTEGER NOT NULL DEFAULT 10,
    display_code            TEXT NOT NULL,
    masked_name             TEXT NOT NULL,
    masked_phone            TEXT NOT NULL,
    prefecture_code         CHAR(2) NOT NULL,
    municipality_code       CHAR(5) NOT NULL,
    nearest_station_code    TEXT NOT NULL,
    job_category_code       TEXT NOT NULL,
    hourly_wage_expectation INTEGER NOT NULL CHECK (hourly_wage_expectation >= 800),
    is_indefinite_employment BOOLEAN NOT NULL DEFAULT FALSE,
    individual_conflict_day INTEGER NOT NULL DEFAULT 1095,
    rest_hours_before_shift INTEGER NOT NULL DEFAULT 14,
    skills                  TEXT[] NOT NULL DEFAULT '{}',
    certifications          TEXT[] NOT NULL DEFAULT '{}',
    created_at              TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS staff_pii_vault (
    staff_id                UUID PRIMARY KEY REFERENCES staff_profiles(staff_id) ON DELETE CASCADE,
    tenant_id               UUID NOT NULL REFERENCES saas_tenants(tenant_id) ON DELETE CASCADE,
    encrypted_full_name     BYTEA NOT NULL,
    encrypted_phone         BYTEA NOT NULL,
    encrypted_email         BYTEA NOT NULL,
    encrypted_address       BYTEA NOT NULL,
    encrypted_my_number_ref BYTEA,
    dek_key_vault_version   TEXT NOT NULL,
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS pii_jit_tickets (
    ticket_id               TEXT PRIMARY KEY,
    tenant_id               UUID NOT NULL REFERENCES saas_tenants(tenant_id) ON DELETE CASCADE,
    approver_id             TEXT NOT NULL,
    grantee_operator_id     TEXT NOT NULL,
    purpose                 TEXT NOT NULL,
    expires_at              TIMESTAMPTZ NOT NULL,
    revoked                 BOOLEAN NOT NULL DEFAULT FALSE
);

CREATE TABLE IF NOT EXISTS pii_velocity_buckets (
    tenant_id               UUID NOT NULL,
    operator_id             TEXT NOT NULL,
    window_hour             TIMESTAMPTZ NOT NULL,
    remaining_tokens        INTEGER NOT NULL DEFAULT 20 CHECK (remaining_tokens >= 0),
    PRIMARY KEY (tenant_id, operator_id, window_hour)
);

CREATE TABLE IF NOT EXISTS pii_audit_ledger (
    entry_id                BIGSERIAL PRIMARY KEY,
    tenant_id               UUID NOT NULL,
    operator_id             TEXT NOT NULL,
    operator_role           TEXT NOT NULL,
    staff_id                UUID NOT NULL,
    action                  TEXT NOT NULL,
    jit_ticket_id           TEXT,
    prev_hash               TEXT NOT NULL,
    entry_hash              TEXT NOT NULL,
    created_at              TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Enable and FORCE Row Level Security on all tenant tables (INV-TENANT-01)
ALTER TABLE staff_profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE staff_profiles FORCE ROW LEVEL SECURITY;

ALTER TABLE staff_pii_vault ENABLE ROW LEVEL SECURITY;
ALTER TABLE staff_pii_vault FORCE ROW LEVEL SECURITY;

ALTER TABLE pii_jit_tickets ENABLE ROW LEVEL SECURITY;
ALTER TABLE pii_jit_tickets FORCE ROW LEVEL SECURITY;

ALTER TABLE pii_velocity_buckets ENABLE ROW LEVEL SECURITY;
ALTER TABLE pii_velocity_buckets FORCE ROW LEVEL SECURITY;

ALTER TABLE pii_audit_ledger ENABLE ROW LEVEL SECURITY;
ALTER TABLE pii_audit_ledger FORCE ROW LEVEL SECURITY;

CREATE POLICY tenant_isolation_staff_profiles ON staff_profiles
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

CREATE POLICY tenant_isolation_staff_pii_vault ON staff_pii_vault
    USING (
        tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid
        AND NULLIF(current_setting('app.current_role', true), '') IN ('Operator', 'BranchManager', 'ComplianceOfficer')
    );

CREATE POLICY tenant_isolation_pii_jit_tickets ON pii_jit_tickets
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

CREATE POLICY tenant_isolation_pii_velocity_buckets ON pii_velocity_buckets
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

CREATE POLICY tenant_isolation_pii_audit_ledger ON pii_audit_ledger
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);
