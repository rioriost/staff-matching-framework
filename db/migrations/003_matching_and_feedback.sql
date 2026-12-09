-- =============================================================================
-- 003_matching_and_feedback.sql
-- Job Orders, Graph/Vector Matching Edges, Assignments & Operator Feedback Loop
-- =============================================================================

CREATE TABLE IF NOT EXISTS job_orders (
    job_id                  UUID PRIMARY KEY,
    tenant_id               UUID NOT NULL REFERENCES saas_tenants(tenant_id) ON DELETE CASCADE,
    client_company_name     TEXT NOT NULL,
    title                   TEXT NOT NULL,
    prefecture_code         CHAR(2) NOT NULL,
    municipality_code       CHAR(5) NOT NULL,
    nearest_station_code    TEXT NOT NULL,
    job_category_code       TEXT NOT NULL,
    offered_hourly_wage     INTEGER NOT NULL CHECK (offered_hourly_wage >= 800),
    org_unit_conflict_day   INTEGER NOT NULL DEFAULT 1095,
    dispatch_end_day        INTEGER NOT NULL DEFAULT 365,
    required_skills         TEXT[] NOT NULL DEFAULT '{}',
    required_certifications TEXT[] NOT NULL DEFAULT '{}',
    hazard_level            SMALLINT NOT NULL DEFAULT 0,
    night_shift_required    BOOLEAN NOT NULL DEFAULT FALSE,
    open_positions          INTEGER NOT NULL DEFAULT 1 CHECK (open_positions >= 1),
    created_at              TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS operator_weight_profiles (
    tenant_id               UUID NOT NULL REFERENCES saas_tenants(tenant_id) ON DELETE CASCADE,
    operator_id             TEXT NOT NULL,
    w_skill_bp              INTEGER NOT NULL DEFAULT 3500,
    w_commute_bp            INTEGER NOT NULL DEFAULT 2000,
    w_wage_bp               INTEGER NOT NULL DEFAULT 2000,
    w_retention_bp          INTEGER NOT NULL DEFAULT 1500,
    w_culture_bp            INTEGER NOT NULL DEFAULT 1000,
    evaluation_count        INTEGER NOT NULL DEFAULT 0,
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (tenant_id, operator_id)
);

CREATE TABLE IF NOT EXISTS matching_evaluations (
    evaluation_id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id               UUID NOT NULL REFERENCES saas_tenants(tenant_id) ON DELETE CASCADE,
    operator_id             TEXT NOT NULL,
    staff_id                UUID NOT NULL REFERENCES staff_profiles(staff_id) ON DELETE CASCADE,
    job_id                  UUID NOT NULL REFERENCES job_orders(job_id) ON DELETE CASCADE,
    is_valid                BOOLEAN NOT NULL,
    reason_codes            TEXT[] NOT NULL DEFAULT '{}',
    operator_note           TEXT NOT NULL DEFAULT '',
    previous_score_bp       INTEGER NOT NULL,
    updated_score_bp        INTEGER NOT NULL,
    retained_90d            BOOLEAN,
    retained_180d           BOOLEAN,
    created_at              TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE job_orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE job_orders FORCE ROW LEVEL SECURITY;

ALTER TABLE operator_weight_profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE operator_weight_profiles FORCE ROW LEVEL SECURITY;

ALTER TABLE matching_evaluations ENABLE ROW LEVEL SECURITY;
ALTER TABLE matching_evaluations FORCE ROW LEVEL SECURITY;

CREATE POLICY tenant_isolation_job_orders ON job_orders
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

CREATE POLICY tenant_isolation_operator_weight_profiles ON operator_weight_profiles
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

CREATE POLICY tenant_isolation_matching_evaluations ON matching_evaluations
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);
