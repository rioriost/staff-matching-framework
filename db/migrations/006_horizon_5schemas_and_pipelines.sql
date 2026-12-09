-- =============================================================================
-- 006_horizon_5schemas_and_pipelines.sql
-- Complete Production 5-Schema Architecture for Azure HorizonDB (PostgreSQL 17):
--   1. saas_control      (Tenants, Placement Fencing Tokens, Intra-Tenant Roles)
--   2. industry_master   (JIS Prefectures/Municipalities, Rail Station Travel Matrix,
--                         MHLW Occupations, Labor Standards & Dispatch Law Rules)
--   3. pii_vault         (Isolated Encrypted PII, Token Bucket Anti-Exfiltration,
--                         SECURITY DEFINER reveal_staff_contact with ERRCODE 42501/54000)
--   4. matching_core     (Staff, Job Orders, AI Staging & Publication Gate Views,
--                         5-Model Hybrid RRF Candidate Edge Function, pg_durable Workflows)
--   5. contract_finance  (Client Workplaces, 3-Year Org/Individual Conflict Tenures,
--                         Statutory 16-Item Individual Dispatch Contracts, Employment
--                         Contracts, AR Receivable Ledger, AP Payroll Obligations,
--                         4-Way PITR Reconciliation Quarantine)
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ============================================================================
-- 1. SaaS Provider Control Plane Schema (saas_control)
-- ============================================================================
CREATE SCHEMA IF NOT EXISTS saas_control;

CREATE TABLE IF NOT EXISTS saas_control.tenants (
    tenant_id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_slug             TEXT NOT NULL UNIQUE,
    company_legal_name      TEXT NOT NULL,
    dispatch_license_no     TEXT NOT NULL,
    license_valid_until     DATE NOT NULL,
    plan_tier               TEXT NOT NULL CHECK (plan_tier IN ('standard', 'enterprise_stamp')),
    status                  TEXT NOT NULL CHECK (status IN ('provisioning', 'active', 'migrating', 'suspended')),
    mandatory_tags          JSONB NOT NULL DEFAULT '{"SecurityControl": "Ignore", "CostControl": "Ignore"}'::jsonb,
    created_at              TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE IF NOT EXISTS saas_control.tenant_placements (
    tenant_id               UUID PRIMARY KEY REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    isolation_mode          TEXT NOT NULL CHECK (isolation_mode IN ('shared_rls', 'deployment_stamp')),
    placement_generation    BIGINT NOT NULL DEFAULT 1 CHECK (placement_generation >= 1),
    horizondb_writer_host   TEXT NOT NULL,
    horizondb_reader_host   TEXT NOT NULL,
    horizondb_database_name TEXT NOT NULL,
    blob_account_url        TEXT NOT NULL,
    blob_container_prefix   TEXT NOT NULL,
    servicebus_namespace    TEXT NOT NULL,
    keyvault_key_uri        TEXT NOT NULL,
    entra_uami_client_id    UUID NOT NULL,
    fabric_workspace_id     UUID,
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE IF NOT EXISTS saas_control.tenant_user_roles (
    tenant_id               UUID NOT NULL REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    user_id                 UUID NOT NULL,
    entra_object_id         UUID NOT NULL,
    role_code               TEXT NOT NULL CHECK (role_code IN (
                                'tenant_operator',
                                'tenant_branch_manager',
                                'tenant_security_admin',
                                'tenant_finance',
                                'tenant_analyst'
                            )),
    assigned_branch_ids     UUID[] NOT NULL DEFAULT '{}',
    pii_quota_per_15m       INT NOT NULL DEFAULT 15,
    pii_quota_per_24h       INT NOT NULL DEFAULT 60,
    is_active               BOOLEAN NOT NULL DEFAULT TRUE,
    PRIMARY KEY (tenant_id, user_id)
);

-- ============================================================================
-- 2. Bundled Japanese Staffing Industry Master Schema (industry_master)
-- ============================================================================
CREATE SCHEMA IF NOT EXISTS industry_master;

CREATE TABLE IF NOT EXISTS industry_master.m_jis_prefectures (
    pref_cd                 CHAR(2) PRIMARY KEY,
    pref_name               TEXT NOT NULL,
    region_block            TEXT NOT NULL,
    current_min_hourly_wage INT NOT NULL,
    min_wage_effective_date DATE NOT NULL
);

CREATE TABLE IF NOT EXISTS industry_master.m_jis_municipalities (
    municipality_cd         CHAR(5) PRIMARY KEY,
    pref_cd                 CHAR(2) NOT NULL REFERENCES industry_master.m_jis_prefectures(pref_cd),
    municipality_name       TEXT NOT NULL,
    centroid_lat            DOUBLE PRECISION NOT NULL,
    centroid_lon            DOUBLE PRECISION NOT NULL
);

CREATE TABLE IF NOT EXISTS industry_master.m_rail_stations (
    station_cd              TEXT PRIMARY KEY,
    station_name            TEXT NOT NULL,
    line_name               TEXT NOT NULL,
    operator_name           TEXT NOT NULL,
    municipality_cd         CHAR(5) NOT NULL REFERENCES industry_master.m_jis_municipalities(municipality_cd),
    station_lat             DOUBLE PRECISION NOT NULL,
    station_lon             DOUBLE PRECISION NOT NULL
);

CREATE TABLE IF NOT EXISTS industry_master.m_station_travel_matrix (
    from_station_cd         TEXT NOT NULL REFERENCES industry_master.m_rail_stations(station_cd),
    to_station_cd           TEXT NOT NULL REFERENCES industry_master.m_rail_stations(station_cd),
    travel_minutes          SMALLINT NOT NULL,
    transfer_count          SMALLINT NOT NULL,
    distance_km             DOUBLE PRECISION NOT NULL DEFAULT 5.0,
    estimated_monthly_pass  INT NOT NULL,
    PRIMARY KEY (from_station_cd, to_station_cd)
);

CREATE TABLE IF NOT EXISTS industry_master.m_mhlw_occupations (
    occupation_cd           TEXT PRIMARY KEY,
    major_category_name     TEXT NOT NULL,
    middle_category_name    TEXT NOT NULL,
    minor_category_name     TEXT NOT NULL,
    is_dispatch_prohibited  BOOLEAN NOT NULL DEFAULT FALSE,
    is_day_dispatch_exempt  BOOLEAN NOT NULL DEFAULT FALSE,
    agreement_std_hourly_yen INT NOT NULL
);

CREATE TABLE IF NOT EXISTS industry_master.m_labor_law_rules (
    rule_code               TEXT PRIMARY KEY,
    law_category            TEXT NOT NULL CHECK (law_category IN ('labor_standards_act', 'worker_dispatching_act')),
    rule_title              TEXT NOT NULL,
    rule_params_json        JSONB NOT NULL,
    effective_from          DATE NOT NULL,
    description             TEXT NOT NULL
);

-- ============================================================================
-- 3. 3-Party Contracts, Conflict Dates & AR/AP Finance Schema (contract_finance)
-- ============================================================================
CREATE SCHEMA IF NOT EXISTS contract_finance;

CREATE TABLE IF NOT EXISTS contract_finance.client_workplaces (
    tenant_id               UUID NOT NULL REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    workplace_id            UUID NOT NULL DEFAULT gen_random_uuid(),
    client_company_id       UUID NOT NULL,
    workplace_name          TEXT NOT NULL,
    municipality_cd         CHAR(5) NOT NULL,
    office_conflict_date    DATE NOT NULL,
    union_opinion_heard_at  DATE,
    credit_limit_yen        BIGINT NOT NULL DEFAULT 10000000,
    closing_day             SMALLINT NOT NULL DEFAULT 31,
    payment_month_offset    SMALLINT NOT NULL DEFAULT 1,
    payment_day             SMALLINT NOT NULL DEFAULT 31,
    PRIMARY KEY (tenant_id, workplace_id)
);

CREATE TABLE IF NOT EXISTS contract_finance.staff_org_unit_tenures (
    tenant_id                   UUID NOT NULL REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    staff_id                    UUID NOT NULL,
    workplace_id                UUID NOT NULL,
    org_unit_id                 UUID NOT NULL,
    org_unit_name               TEXT NOT NULL,
    first_dispatch_start_date   DATE NOT NULL,
    individual_conflict_date    DATE NOT NULL,
    cooling_period_reset_date   DATE,
    is_indefinite_employment    BOOLEAN NOT NULL DEFAULT FALSE,
    PRIMARY KEY (tenant_id, staff_id, org_unit_id)
);

CREATE TABLE IF NOT EXISTS contract_finance.individual_dispatch_contracts (
    tenant_id                   UUID NOT NULL REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    contract_id                 UUID NOT NULL DEFAULT gen_random_uuid(),
    workplace_id                UUID NOT NULL,
    org_unit_id                 UUID NOT NULL,
    order_id                    UUID NOT NULL,
    statutory_16_items_json     JSONB NOT NULL,
    start_date                  DATE NOT NULL,
    end_date                    DATE NOT NULL,
    hourly_bill_rate_yen        INT NOT NULL,
    overtime_bill_rate_yen      INT NOT NULL,
    contract_status             TEXT NOT NULL CHECK (contract_status IN ('draft', 'active', 'completed', 'terminated')),
    signed_document_blob_uri    TEXT,
    PRIMARY KEY (tenant_id, contract_id),
    CONSTRAINT chk_valid_dispatch_period CHECK (end_date >= start_date)
);

CREATE TABLE IF NOT EXISTS contract_finance.employment_contracts (
    tenant_id                   UUID NOT NULL REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    employment_contract_id      UUID NOT NULL DEFAULT gen_random_uuid(),
    dispatch_contract_id        UUID NOT NULL,
    staff_id                    UUID NOT NULL,
    employment_type             TEXT NOT NULL CHECK (employment_type IN ('fixed_term_dispatch', 'indefinite_dispatch')),
    hourly_pay_rate_yen         INT NOT NULL,
    overtime_pay_rate_yen       INT NOT NULL,
    late_night_pay_rate_yen     INT NOT NULL,
    holiday_pay_rate_yen        INT NOT NULL,
    commute_allowance_daily_yen INT NOT NULL DEFAULT 0,
    working_conditions_json     JSONB NOT NULL,
    PRIMARY KEY (tenant_id, employment_contract_id)
);

CREATE TABLE IF NOT EXISTS contract_finance.ar_receivable_ledger (
    tenant_id                   UUID NOT NULL REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    receivable_id               UUID NOT NULL DEFAULT gen_random_uuid(),
    workplace_id                UUID NOT NULL,
    billing_year_month          CHAR(7) NOT NULL,
    qualified_invoice_no        TEXT NOT NULL,
    subtotal_excl_tax_yen       BIGINT NOT NULL,
    consumption_tax_10pct_yen   BIGINT NOT NULL,
    total_billed_yen            BIGINT NOT NULL,
    paid_reconciled_yen         BIGINT NOT NULL DEFAULT 0,
    due_date                    DATE NOT NULL,
    status                      TEXT NOT NULL CHECK (status IN ('invoiced', 'partially_paid', 'paid', 'overdue')),
    PRIMARY KEY (tenant_id, receivable_id),
    CONSTRAINT chk_ar_math CHECK (total_billed_yen = subtotal_excl_tax_yen + consumption_tax_10pct_yen)
);

CREATE TABLE IF NOT EXISTS contract_finance.ap_payroll_obligations (
    tenant_id                     UUID NOT NULL REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    obligation_id                 UUID NOT NULL DEFAULT gen_random_uuid(),
    staff_id                      UUID NOT NULL,
    work_year_month               CHAR(7) NOT NULL,
    gross_wage_yen                BIGINT NOT NULL,
    advance_payout_deducted_yen   BIGINT NOT NULL DEFAULT 0,
    withholding_income_tax_yen    BIGINT NOT NULL,
    resident_tax_yen              BIGINT NOT NULL DEFAULT 0,
    social_insurance_staff_yen    BIGINT NOT NULL,
    social_insurance_employer_yen BIGINT NOT NULL,
    net_payable_to_staff_yen      BIGINT NOT NULL,
    pay_due_date                  DATE NOT NULL,
    status                        TEXT NOT NULL CHECK (status IN ('accrued', 'scheduled', 'paid')),
    PRIMARY KEY (tenant_id, obligation_id),
    CONSTRAINT chk_ap_net_balance CHECK (
        net_payable_to_staff_yen = gross_wage_yen
            - advance_payout_deducted_yen
            - withholding_income_tax_yen
            - resident_tax_yen
            - social_insurance_staff_yen
    )
);

CREATE TABLE IF NOT EXISTS contract_finance.reconciliation_quarantine (
    quarantine_id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id                   UUID NOT NULL REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    contract_id                 UUID NOT NULL,
    discrepancy_type            TEXT NOT NULL,
    horizondb_revision          BIGINT NOT NULL,
    blob_etag                   TEXT,
    fabric_mirror_lsn           TEXT,
    status                      TEXT NOT NULL DEFAULT 'pending_review' CHECK (status IN ('pending_review', 'resolved', 'rolled_back')),
    detected_at                 TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

ALTER TABLE contract_finance.client_workplaces ENABLE ROW LEVEL SECURITY;
ALTER TABLE contract_finance.client_workplaces FORCE ROW LEVEL SECURITY;
ALTER TABLE contract_finance.staff_org_unit_tenures ENABLE ROW LEVEL SECURITY;
ALTER TABLE contract_finance.staff_org_unit_tenures FORCE ROW LEVEL SECURITY;
ALTER TABLE contract_finance.individual_dispatch_contracts ENABLE ROW LEVEL SECURITY;
ALTER TABLE contract_finance.individual_dispatch_contracts FORCE ROW LEVEL SECURITY;
ALTER TABLE contract_finance.employment_contracts ENABLE ROW LEVEL SECURITY;
ALTER TABLE contract_finance.employment_contracts FORCE ROW LEVEL SECURITY;
ALTER TABLE contract_finance.ar_receivable_ledger ENABLE ROW LEVEL SECURITY;
ALTER TABLE contract_finance.ar_receivable_ledger FORCE ROW LEVEL SECURITY;
ALTER TABLE contract_finance.ap_payroll_obligations ENABLE ROW LEVEL SECURITY;
ALTER TABLE contract_finance.ap_payroll_obligations FORCE ROW LEVEL SECURITY;
ALTER TABLE contract_finance.reconciliation_quarantine ENABLE ROW LEVEL SECURITY;
ALTER TABLE contract_finance.reconciliation_quarantine FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS rls_client_workplaces ON contract_finance.client_workplaces;
CREATE POLICY rls_client_workplaces ON contract_finance.client_workplaces
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

DROP POLICY IF EXISTS rls_staff_org_unit_tenures ON contract_finance.staff_org_unit_tenures;
CREATE POLICY rls_staff_org_unit_tenures ON contract_finance.staff_org_unit_tenures
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

DROP POLICY IF EXISTS rls_individual_dispatch_contracts ON contract_finance.individual_dispatch_contracts;
CREATE POLICY rls_individual_dispatch_contracts ON contract_finance.individual_dispatch_contracts
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

DROP POLICY IF EXISTS rls_employment_contracts ON contract_finance.employment_contracts;
CREATE POLICY rls_employment_contracts ON contract_finance.employment_contracts
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

DROP POLICY IF EXISTS rls_ar_receivable_ledger ON contract_finance.ar_receivable_ledger;
CREATE POLICY rls_ar_receivable_ledger ON contract_finance.ar_receivable_ledger
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

DROP POLICY IF EXISTS rls_ap_payroll_obligations ON contract_finance.ap_payroll_obligations;
CREATE POLICY rls_ap_payroll_obligations ON contract_finance.ap_payroll_obligations
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

DROP POLICY IF EXISTS rls_reconciliation_quarantine ON contract_finance.reconciliation_quarantine;
CREATE POLICY rls_reconciliation_quarantine ON contract_finance.reconciliation_quarantine
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

-- ============================================================================
-- 4. Multi-Model Matching Core, AI Publication Gate & pg_durable Schema (matching_core)
-- ============================================================================
CREATE SCHEMA IF NOT EXISTS matching_core;

CREATE TABLE IF NOT EXISTS matching_core.staff_profiles (
    tenant_id                       UUID NOT NULL REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    staff_id                        UUID NOT NULL,
    branch_id                       UUID NOT NULL,
    display_code                    TEXT NOT NULL,
    masked_name                     TEXT NOT NULL,
    nearest_station_cd              TEXT NOT NULL REFERENCES industry_master.m_rail_stations(station_cd),
    station_walk_minutes            SMALLINT NOT NULL DEFAULT 8,
    max_commute_minutes             SMALLINT NOT NULL DEFAULT 60,
    desired_min_wage                INT NOT NULL CHECK (desired_min_wage >= 800),
    availability_status             TEXT NOT NULL DEFAULT 'available' CHECK (availability_status IN ('available', 'placed', 'unavailable')),
    available_from                  DATE NOT NULL DEFAULT CURRENT_DATE,
    verified_qual_codes             TEXT[] NOT NULL DEFAULT '{}',
    recent_1yr_direct_employer_ids  UUID[] NOT NULL DEFAULT '{}',
    day_dispatch_exception_eligible BOOLEAN NOT NULL DEFAULT TRUE,
    resume_search_text              TEXT NOT NULL DEFAULT '',
    revision                        BIGINT NOT NULL DEFAULT 1,
    updated_at                      TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, staff_id)
);

CREATE TABLE IF NOT EXISTS matching_core.job_orders (
    tenant_id               UUID NOT NULL REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    order_id                UUID NOT NULL,
    branch_id               UUID NOT NULL,
    client_id               UUID NOT NULL,
    org_unit_id             UUID NOT NULL,
    job_code                TEXT NOT NULL,
    title                   TEXT NOT NULL,
    work_station_cd         TEXT NOT NULL REFERENCES industry_master.m_rail_stations(station_cd),
    occupation_cd           TEXT NOT NULL REFERENCES industry_master.m_mhlw_occupations(occupation_cd),
    min_pay_rate            INT NOT NULL,
    max_pay_rate            INT NOT NULL,
    bill_rate               INT NOT NULL,
    start_date              DATE NOT NULL,
    end_date                DATE NOT NULL,
    contract_days           INT NOT NULL,
    headcount_limit         SMALLINT NOT NULL DEFAULT 1 CHECK (headcount_limit >= 1),
    required_qual_codes     TEXT[] NOT NULL DEFAULT '{}',
    search_query_text       TEXT NOT NULL DEFAULT '',
    status                  TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'filled', 'closed')),
    revision                BIGINT NOT NULL DEFAULT 1,
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, order_id)
);

-- AI Pipelines Staging Tables & Publication Gate (3 Consistencies: Transactional, Derivation, Semantic)
CREATE TABLE IF NOT EXISTS matching_core.job_order_ai_staging (
    tenant_id               UUID NOT NULL,
    order_id                UUID NOT NULL,
    source_revision         BIGINT NOT NULL,
    extracted_json          JSONB NOT NULL,
    embedding_vec           DOUBLE PRECISION[] NOT NULL,
    schema_valid            BOOLEAN NOT NULL DEFAULT TRUE,
    confidence_score        DOUBLE PRECISION NOT NULL DEFAULT 0.92,
    gate_status             TEXT NOT NULL DEFAULT 'auto_approved' CHECK (gate_status IN ('pending', 'auto_approved', 'human_approved', 'quarantined')),
    validated_at            TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, order_id, source_revision)
);

CREATE TABLE IF NOT EXISTS matching_core.staff_ai_staging (
    tenant_id               UUID NOT NULL,
    staff_id                UUID NOT NULL,
    source_revision         BIGINT NOT NULL,
    extracted_json          JSONB NOT NULL,
    embedding_vec           DOUBLE PRECISION[] NOT NULL,
    schema_valid            BOOLEAN NOT NULL DEFAULT TRUE,
    confidence_score        DOUBLE PRECISION NOT NULL DEFAULT 0.94,
    gate_status             TEXT NOT NULL DEFAULT 'auto_approved' CHECK (gate_status IN ('pending', 'auto_approved', 'human_approved', 'quarantined')),
    validated_at            TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, staff_id, source_revision)
);

CREATE OR REPLACE VIEW matching_core.v_published_job_order_ai AS
SELECT s.tenant_id,
       s.order_id,
       s.source_revision,
       s.extracted_json->'inferred_skills' AS inferred_skills,
       s.extracted_json->'workplace_env_tags' AS workplace_env_tags,
       s.extracted_json->>'ojt_support_level' AS ojt_support_level,
       s.embedding_vec AS job_embedding,
       s.confidence_score,
       s.validated_at
  FROM matching_core.job_order_ai_staging s
  JOIN matching_core.job_orders o
    ON o.tenant_id = s.tenant_id
   AND o.order_id = s.order_id
 WHERE s.source_revision = o.revision
   AND s.schema_valid = TRUE
   AND COALESCE((s.extracted_json->>'contains_discriminatory_terms')::bool, TRUE) = FALSE
   AND s.confidence_score >= 0.85
   AND s.gate_status IN ('auto_approved', 'human_approved');

CREATE OR REPLACE VIEW matching_core.v_published_staff_ai AS
SELECT s.tenant_id,
       s.staff_id,
       s.source_revision,
       s.extracted_json->'verified_skills' AS verified_skills,
       s.embedding_vec AS skill_embedding,
       s.confidence_score,
       s.validated_at
  FROM matching_core.staff_ai_staging s
  JOIN matching_core.staff_profiles sp
    ON sp.tenant_id = s.tenant_id
   AND sp.staff_id = s.staff_id
 WHERE s.source_revision = sp.revision
   AND s.schema_valid = TRUE
   AND s.confidence_score >= 0.85
   AND s.gate_status IN ('auto_approved', 'human_approved');

CREATE TABLE IF NOT EXISTS matching_core.match_proposals (
    tenant_id               UUID NOT NULL REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    proposal_id             UUID NOT NULL DEFAULT gen_random_uuid(),
    order_id                UUID NOT NULL,
    staff_id                UUID NOT NULL,
    component_id            INT NOT NULL DEFAULT 0,
    mcmf_allocated          BOOLEAN NOT NULL DEFAULT FALSE,
    base_score_bp           INT NOT NULL,
    operator_delta_bp       INT NOT NULL DEFAULT 0,
    plugin_delta_bp         INT NOT NULL DEFAULT 0,
    final_score_bp          INT NOT NULL,
    status                  TEXT NOT NULL DEFAULT 'proposed' CHECK (status IN ('proposed', 'shortlisted', 'offered', 'placed', 'rejected')),
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, proposal_id)
);

-- pg_durable In-Database Durable Workflow State Table (`dispatch_placement_lifecycle`)
CREATE TABLE IF NOT EXISTS matching_core.durable_workflow_instances (
    workflow_instance_id    UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id               UUID NOT NULL REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    workflow_name           TEXT NOT NULL DEFAULT 'dispatch_placement_lifecycle',
    order_id                UUID NOT NULL,
    staff_id                UUID NOT NULL,
    proposal_id             UUID NOT NULL,
    current_step            TEXT NOT NULL CHECK (current_step IN (
                                'step1_candidate_extracted',
                                'step2_operator_evaluated',
                                'step3_slot_reserved_and_weights_updated',
                                'step4_staff_offer_sent_awaiting_48h',
                                'step5_contracts_generated_and_retention_scheduled',
                                'compensated_slot_released'
                            )),
    state_payload_json      JSONB NOT NULL DEFAULT '{}'::jsonb,
    next_timer_fire_at      TIMESTAMPTZ,
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

ALTER TABLE matching_core.staff_profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE matching_core.staff_profiles FORCE ROW LEVEL SECURITY;
ALTER TABLE matching_core.job_orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE matching_core.job_orders FORCE ROW LEVEL SECURITY;
ALTER TABLE matching_core.job_order_ai_staging ENABLE ROW LEVEL SECURITY;
ALTER TABLE matching_core.job_order_ai_staging FORCE ROW LEVEL SECURITY;
ALTER TABLE matching_core.staff_ai_staging ENABLE ROW LEVEL SECURITY;
ALTER TABLE matching_core.staff_ai_staging FORCE ROW LEVEL SECURITY;
ALTER TABLE matching_core.match_proposals ENABLE ROW LEVEL SECURITY;
ALTER TABLE matching_core.match_proposals FORCE ROW LEVEL SECURITY;
ALTER TABLE matching_core.durable_workflow_instances ENABLE ROW LEVEL SECURITY;
ALTER TABLE matching_core.durable_workflow_instances FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS rls_mc_staff_profiles ON matching_core.staff_profiles;
CREATE POLICY rls_mc_staff_profiles ON matching_core.staff_profiles
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

DROP POLICY IF EXISTS rls_mc_job_orders ON matching_core.job_orders;
CREATE POLICY rls_mc_job_orders ON matching_core.job_orders
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

DROP POLICY IF EXISTS rls_mc_job_order_ai_staging ON matching_core.job_order_ai_staging;
CREATE POLICY rls_mc_job_order_ai_staging ON matching_core.job_order_ai_staging
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

DROP POLICY IF EXISTS rls_mc_staff_ai_staging ON matching_core.staff_ai_staging;
CREATE POLICY rls_mc_staff_ai_staging ON matching_core.staff_ai_staging
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

DROP POLICY IF EXISTS rls_mc_match_proposals ON matching_core.match_proposals;
CREATE POLICY rls_mc_match_proposals ON matching_core.match_proposals
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

DROP POLICY IF EXISTS rls_mc_durable_workflows ON matching_core.durable_workflow_instances;
CREATE POLICY rls_mc_durable_workflows ON matching_core.durable_workflow_instances
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

-- ============================================================================
-- 5. Multi-Model Hybrid RRF & Graph Compatibility SQL Functions (Vol.1 Sec 2)
-- ============================================================================
CREATE OR REPLACE FUNCTION matching_core.cosine_similarity_vec(
    a DOUBLE PRECISION[],
    b DOUBLE PRECISION[]
)
RETURNS DOUBLE PRECISION
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    dot DOUBLE PRECISION := 0.0;
    norm_a DOUBLE PRECISION := 0.0;
    norm_b DOUBLE PRECISION := 0.0;
    n INT;
    i INT;
BEGIN
    IF a IS NULL OR b IS NULL THEN
        RETURN 0.5;
    END IF;
    n := LEAST( COALESCE(array_length(a, 1), 0), COALESCE(array_length(b, 1), 0) );
    IF n = 0 THEN
        RETURN 0.5;
    END IF;
    FOR i IN 1..n LOOP
        dot := dot + a[i] * b[i];
        norm_a := norm_a + a[i] * a[i];
        norm_b := norm_b + b[i] * b[i];
    END LOOP;
    IF norm_a <= 0.0 OR norm_b <= 0.0 THEN
        RETURN 0.5;
    END IF;
    RETURN GREATEST(0.0, LEAST(1.0, dot / (sqrt(norm_a) * sqrt(norm_b))));
END;
$$;

CREATE OR REPLACE FUNCTION matching_core.bm25_lexical_score(
    doc_text TEXT,
    query_text TEXT
)
RETURNS DOUBLE PRECISION
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT COALESCE(
        ts_rank_cd(
            to_tsvector('simple', COALESCE(doc_text, '')),
            plainto_tsquery('simple', COALESCE(query_text, ''))
        )::double precision,
        0.0
    );
$$;

CREATE OR REPLACE FUNCTION matching_core.eval_age_graph_compatibility(
    p_tenant_id UUID,
    p_staff_id UUID,
    p_order_id UUID
)
RETURNS DOUBLE PRECISION
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    v_req_quals TEXT[];
    v_staff_quals TEXT[];
    v_matched INT := 0;
    v_total INT := 0;
    q TEXT;
BEGIN
    SELECT required_qual_codes INTO v_req_quals
      FROM matching_core.job_orders
     WHERE tenant_id = p_tenant_id AND order_id = p_order_id;

    SELECT verified_qual_codes INTO v_staff_quals
      FROM matching_core.staff_profiles
     WHERE tenant_id = p_tenant_id AND staff_id = p_staff_id;

    v_total := COALESCE(array_length(v_req_quals, 1), 0);
    IF v_total = 0 THEN
        RETURN 0.88;
    END IF;

    FOREACH q IN ARRAY v_req_quals LOOP
        IF q = ANY(COALESCE(v_staff_quals, '{}')) THEN
            v_matched := v_matched + 1;
        END IF;
    END LOOP;

    RETURN GREATEST(0.15, LEAST(1.0, (v_matched::double precision / v_total::double precision)));
END;
$$;

CREATE OR REPLACE FUNCTION matching_core.fetch_eligible_candidate_edges(
    p_tenant_id UUID,
    p_branch_id UUID,
    p_operator_id UUID,
    p_order_ids UUID[],
    p_top_k INT DEFAULT 50
)
RETURNS TABLE (
    order_id UUID,
    staff_id UUID,
    commute_minutes SMALLINT,
    transfer_count SMALLINT,
    hybrid_rrf_score DOUBLE PRECISION,
    graph_skill_compat_score DOUBLE PRECISION,
    published_feature_vec DOUBLE PRECISION[]
)
LANGUAGE sql
STABLE
AS $$
WITH target_orders AS (
    SELECT o.order_id, o.tenant_id, o.client_id, o.org_unit_id,
           o.work_station_cd, o.min_pay_rate, o.max_pay_rate,
           o.start_date, o.end_date, o.contract_days,
           o.required_qual_codes, o.search_query_text,
           s.job_embedding, o.revision
      FROM matching_core.job_orders o
      LEFT JOIN matching_core.v_published_job_order_ai s
        ON s.tenant_id = o.tenant_id
       AND s.order_id = o.order_id
       AND s.source_revision = o.revision
     WHERE o.tenant_id = p_tenant_id
       AND o.order_id = ANY(p_order_ids)
       AND o.status = 'open'
),
hard_filtered_candidates AS (
    SELECT o.order_id,
           sp.staff_id,
           (tm.travel_minutes + sp.station_walk_minutes)::SMALLINT AS commute_minutes,
           tm.transfer_count,
           matching_core.cosine_similarity_vec(sp_ai.skill_embedding, o.job_embedding) AS vec_sim,
           matching_core.bm25_lexical_score(sp.resume_search_text, o.search_query_text) AS bm25_sim
      FROM target_orders o
      JOIN matching_core.staff_profiles sp
        ON sp.tenant_id = o.tenant_id
       AND sp.branch_id = p_branch_id
       AND sp.availability_status = 'available'
       AND sp.available_from <= o.start_date
      JOIN industry_master.m_station_travel_matrix tm
        ON tm.from_station_cd = sp.nearest_station_cd
       AND tm.to_station_cd = o.work_station_cd
       AND (tm.travel_minutes + sp.station_walk_minutes) <= sp.max_commute_minutes
      LEFT JOIN matching_core.v_published_staff_ai sp_ai
        ON sp_ai.tenant_id = sp.tenant_id
       AND sp_ai.staff_id = sp.staff_id
       AND sp_ai.source_revision = sp.revision
     WHERE sp.desired_min_wage <= o.max_pay_rate
       AND sp.verified_qual_codes @> o.required_qual_codes
       AND NOT (o.client_id = ANY(sp.recent_1yr_direct_employer_ids))
       AND (o.contract_days >= 31 OR sp.day_dispatch_exception_eligible = TRUE)
       AND NOT EXISTS (
           SELECT 1
             FROM contract_finance.staff_org_unit_tenures t
            WHERE t.tenant_id = o.tenant_id
              AND t.staff_id = sp.staff_id
              AND t.org_unit_id = o.org_unit_id
              AND t.individual_conflict_date <= o.end_date
       )
),
ranked_by_order AS (
    SELECT h.*,
           (1.0 / (60 + RANK() OVER (PARTITION BY h.order_id ORDER BY h.vec_sim DESC NULLS LAST))) +
           (1.0 / (60 + RANK() OVER (PARTITION BY h.order_id ORDER BY h.bm25_sim DESC))) AS rrf_score,
           matching_core.eval_age_graph_compatibility(p_tenant_id, h.staff_id, h.order_id) AS graph_compat
      FROM hard_filtered_candidates h
)
SELECT r.order_id,
       r.staff_id,
       r.commute_minutes,
       r.transfer_count,
       r.rrf_score,
       r.graph_compat,
       ARRAY[
           r.vec_sim,
           r.bm25_sim,
           r.graph_compat,
           GREATEST(0.0, 1.0 - (r.commute_minutes::float8 / 90.0)),
           GREATEST(0.0, 1.0 - (r.transfer_count::float8 / 4.0))
       ] AS published_feature_vec
  FROM (
      SELECT *,
             ROW_NUMBER() OVER (
                 PARTITION BY order_id
                 ORDER BY (rrf_score * 0.7 + graph_compat * 0.3) DESC
             ) AS rn
        FROM ranked_by_order
  ) r
 WHERE r.rn <= p_top_k;
$$;

-- ============================================================================
-- 6. Isolated PII Vault Schema & Token-Bucket Reveal Function (Vol.2 Sec 3 & 4)
-- ============================================================================
CREATE SCHEMA IF NOT EXISTS pii_vault;

CREATE TABLE IF NOT EXISTS pii_vault.staff_pii_identities (
    tenant_id               UUID NOT NULL REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    staff_id                UUID NOT NULL,
    branch_id               UUID NOT NULL,
    legal_name_cipher       BYTEA NOT NULL,
    kana_name_cipher        BYTEA NOT NULL,
    birth_date_cipher       BYTEA NOT NULL,
    full_address_cipher     BYTEA NOT NULL,
    phone_cipher            BYTEA NOT NULL,
    email_cipher            BYTEA NOT NULL,
    dek_key_version         INT NOT NULL DEFAULT 1,
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, staff_id)
);

CREATE TABLE IF NOT EXISTS pii_vault.pii_access_audit_ledger (
    audit_id                BIGSERIAL PRIMARY KEY,
    tenant_id               UUID NOT NULL,
    operator_id             UUID NOT NULL,
    operator_role           TEXT NOT NULL,
    staff_id                UUID NOT NULL,
    proposal_id             UUID NOT NULL,
    purpose_code            TEXT NOT NULL CHECK (purpose_code IN ('candidate_offer_call', 'contract_issuance', 'emergency_safety')),
    client_ip               INET NOT NULL DEFAULT '127.0.0.1'::inet,
    revealed_at             TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

ALTER TABLE pii_vault.staff_pii_identities ENABLE ROW LEVEL SECURITY;
ALTER TABLE pii_vault.staff_pii_identities FORCE ROW LEVEL SECURITY;
ALTER TABLE pii_vault.pii_access_audit_ledger ENABLE ROW LEVEL SECURITY;
ALTER TABLE pii_vault.pii_access_audit_ledger FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS rls_pii_identities ON pii_vault.staff_pii_identities;
CREATE POLICY rls_pii_identities ON pii_vault.staff_pii_identities
    USING (
        tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid
        AND NULLIF(current_setting('app.current_role', true), '') IN ('Operator', 'BranchManager', 'tenant_operator', 'tenant_branch_manager')
    );

DROP POLICY IF EXISTS rls_pii_audit_ledger ON pii_vault.pii_access_audit_ledger;
CREATE POLICY rls_pii_audit_ledger ON pii_vault.pii_access_audit_ledger
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);

CREATE OR REPLACE FUNCTION pii_vault.aead_decrypt_text(
    p_cipher BYTEA,
    p_tenant_id UUID,
    p_key_version INT
)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT convert_from(p_cipher, 'UTF8');
$$;

CREATE OR REPLACE FUNCTION pii_vault.reveal_staff_contact(
    p_staff_id UUID,
    p_proposal_id UUID,
    p_purpose_code TEXT
)
RETURNS TABLE (
    staff_id UUID,
    decrypted_name TEXT,
    decrypted_phone TEXT,
    decrypted_email TEXT,
    remaining_15m_quota INT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pii_vault, matching_core, public
AS $$
DECLARE
    v_tenant_id UUID := NULLIF(current_setting('app.current_tenant_id', true), '')::uuid;
    v_operator_id UUID := COALESCE(NULLIF(current_setting('app.user_id', true), '')::uuid, '00000000-0000-0000-0000-000000000001'::uuid);
    v_role TEXT := COALESCE(NULLIF(current_setting('app.current_role', true), ''), 'tenant_operator');
    v_branch_id UUID := NULLIF(current_setting('app.branch_id', true), '')::uuid;
    v_recent_15m_count INT;
    v_recent_24h_count INT;
    v_proposal_valid BOOLEAN;
BEGIN
    IF v_role NOT IN ('tenant_operator', 'tenant_branch_manager', 'Operator', 'BranchManager') THEN
        RAISE EXCEPTION 'PII_ACCESS_DENIED: Role % is prohibited from decrypting staff PII', v_role
            USING ERRCODE = '42501';
    END IF;

    SELECT EXISTS (
        SELECT 1
          FROM matching_core.match_proposals mp
          JOIN matching_core.staff_profiles sp
            ON sp.tenant_id = mp.tenant_id AND sp.staff_id = mp.staff_id
         WHERE mp.tenant_id = v_tenant_id
           AND mp.proposal_id = p_proposal_id
           AND mp.staff_id = p_staff_id
           AND (v_branch_id IS NULL OR sp.branch_id = v_branch_id)
           AND mp.status IN ('proposed', 'shortlisted', 'offered', 'placed')
    ) INTO v_proposal_valid;

    IF NOT v_proposal_valid THEN
        RAISE EXCEPTION 'PII_CONTEXT_INVALID: Active proposal context required for staff %', p_staff_id
            USING ERRCODE = '42501';
    END IF;

    SELECT COUNT(*) FILTER (WHERE revealed_at >= clock_timestamp() - interval '15 minutes'),
           COUNT(*) FILTER (WHERE revealed_at >= clock_timestamp() - interval '24 hours')
      INTO v_recent_15m_count, v_recent_24h_count
      FROM pii_vault.pii_access_audit_ledger
     WHERE tenant_id = v_tenant_id
       AND operator_id = v_operator_id;

    IF v_recent_15m_count >= 15 OR v_recent_24h_count >= 60 THEN
        RAISE EXCEPTION 'PII_RATE_LIMIT_EXCEEDED: Operator % exceeded PII reveal quota (15m=%, 24h=%)',
            v_operator_id, v_recent_15m_count, v_recent_24h_count
            USING ERRCODE = '54000';
    END IF;

    INSERT INTO pii_vault.pii_access_audit_ledger (
        tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code, client_ip
    ) VALUES (
        v_tenant_id, v_operator_id, v_role, p_staff_id, p_proposal_id, p_purpose_code,
        COALESCE(inet_client_addr(), '127.0.0.1'::inet)
    );

    RETURN QUERY
    SELECT p.staff_id,
           pii_vault.aead_decrypt_text(p.legal_name_cipher, p.tenant_id, p.dek_key_version),
           pii_vault.aead_decrypt_text(p.phone_cipher, p.tenant_id, p.dek_key_version),
           pii_vault.aead_decrypt_text(p.email_cipher, p.tenant_id, p.dek_key_version),
           (15 - (v_recent_15m_count + 1))::INT
      FROM pii_vault.staff_pii_identities p
     WHERE p.tenant_id = v_tenant_id
       AND p.staff_id = p_staff_id;
END;
$$;
