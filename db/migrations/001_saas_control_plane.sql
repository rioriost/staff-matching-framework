-- =============================================================================
-- 001_saas_control_plane.sql
-- SaaS Provider Control Plane Schema: Tenants, Deployment Stacks, Plans, Audit
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE IF NOT EXISTS saas_tenants (
    tenant_id           UUID PRIMARY KEY,
    tenant_slug         TEXT NOT NULL UNIQUE,
    tenant_name         TEXT NOT NULL,
    isolation_mode      TEXT NOT NULL CHECK (isolation_mode IN ('SharedPoolRls', 'DeploymentStamp')),
    stamp_id            INTEGER NOT NULL DEFAULT 10,
    deployment_stack    TEXT NOT NULL,
    stack_status        TEXT NOT NULL DEFAULT 'Succeeded',
    azure_region        TEXT NOT NULL DEFAULT 'japaneast',
    storage_container   TEXT NOT NULL,
    key_vault_key_uri   TEXT NOT NULL,
    mandatory_tags      JSONB NOT NULL DEFAULT '{"SecurityControl": "Ignore", "CostControl": "Ignore"}'::jsonb,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS saas_tenant_subscriptions (
    subscription_id     UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id           UUID NOT NULL REFERENCES saas_tenants(tenant_id) ON DELETE CASCADE,
    plan_tier           TEXT NOT NULL CHECK (plan_tier IN ('StandardRls', 'EnterpriseStamp')),
    monthly_match_quota INTEGER NOT NULL DEFAULT 50000,
    hourly_pii_budget   INTEGER NOT NULL DEFAULT 20,
    fabric_iq_enabled   BOOLEAN NOT NULL DEFAULT TRUE,
    active              BOOLEAN NOT NULL DEFAULT TRUE,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS saas_deployment_stack_events (
    event_id            BIGSERIAL PRIMARY KEY,
    tenant_id           UUID NOT NULL,
    stack_name          TEXT NOT NULL,
    operation           TEXT NOT NULL CHECK (operation IN ('CreateStack', 'UpdateStack', 'DeleteStackPurge')),
    action_on_unmanage  TEXT NOT NULL DEFAULT 'deleteAll',
    deny_settings_mode  TEXT NOT NULL DEFAULT 'denyDelete',
    applied_tags        JSONB NOT NULL DEFAULT '{"SecurityControl": "Ignore", "CostControl": "Ignore"}'::jsonb,
    status              TEXT NOT NULL,
    executed_at         TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
