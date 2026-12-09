-- =============================================================================
-- 005_master_data_tables.sql
-- Bundled Japanese Staffing Master Data Schema (Read-Only Shared Reference)
-- =============================================================================

CREATE TABLE IF NOT EXISTS master_prefectures (
    prefecture_code         CHAR(2) PRIMARY KEY,
    prefecture_name_ja      TEXT NOT NULL,
    prefecture_name_en      TEXT NOT NULL,
    region_block            TEXT NOT NULL,
    regional_min_wage_yen   INTEGER NOT NULL,
    effective_from          DATE NOT NULL
);

CREATE TABLE IF NOT EXISTS master_municipalities (
    municipality_code       CHAR(5) PRIMARY KEY,
    prefecture_code         CHAR(2) NOT NULL REFERENCES master_prefectures(prefecture_code),
    municipality_name_ja    TEXT NOT NULL,
    latitude                DOUBLE PRECISION NOT NULL,
    longitude               DOUBLE PRECISION NOT NULL
);

CREATE TABLE IF NOT EXISTS master_job_categories (
    job_category_code       TEXT PRIMARY KEY,
    isco_08_code            CHAR(4) NOT NULL,
    category_name_ja        TEXT NOT NULL,
    category_group          TEXT NOT NULL,
    legal_dispatch_allowed  BOOLEAN NOT NULL DEFAULT TRUE,
    restriction_law_article TEXT,
    standard_margin_bp      INTEGER NOT NULL DEFAULT 2800
);

CREATE TABLE IF NOT EXISTS master_labor_law_rules (
    rule_code               TEXT PRIMARY KEY,
    law_name_ja             TEXT NOT NULL,
    article_ref             TEXT NOT NULL,
    rule_summary_ja         TEXT NOT NULL,
    hard_constraint         BOOLEAN NOT NULL DEFAULT TRUE,
    threshold_value         INTEGER NOT NULL,
    threshold_unit          TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS master_contract_templates (
    template_code           TEXT PRIMARY KEY,
    contract_type           TEXT NOT NULL CHECK (contract_type IN ('BasicDispatch', 'IndividualDispatch', 'EmploymentNotice', 'AccountsReceivable', 'AccountsPayable')),
    title_ja                TEXT NOT NULL,
    mandatory_clauses_ja    TEXT[] NOT NULL,
    payment_site_days       INTEGER NOT NULL DEFAULT 30,
    invoice_qualified_flag  BOOLEAN NOT NULL DEFAULT TRUE
);
