-- Disposable PostgreSQL fixture only, after migrations and seeds.
-- The pre-011 readiness regression deliberately runs before the fence exists.
SELECT to_regprocedure('saas_control.lock_shared_placement(uuid,bigint)') IS NULL AS production_runtime_fixture_unfenced \gset
REVOKE EXECUTE ON FUNCTION matching_core.verified_dispatch_edges(uuid, uuid, uuid, uuid[]),
    matching_core.verified_dispatch_order_ids(uuid, uuid, uuid[]),
    matching_core.eligible_candidate_pairs(uuid, uuid, uuid[]) FROM PUBLIC;
CREATE ROLE staffmatch_runtime LOGIN NOSUPERUSER NOBYPASSRLS PASSWORD :'runtime_password';
\set runtime_role staffmatch_runtime
\ir ../grants/production_runtime.sql

CREATE ROLE staffmatch_runtime_missing_grant LOGIN NOSUPERUSER NOBYPASSRLS PASSWORD :'runtime_password';
\set runtime_role staffmatch_runtime_missing_grant
\ir ../grants/production_runtime.sql
REVOKE SELECT ON matching_core.staff_ai_staging FROM staffmatch_runtime_missing_grant;
\if :has_embedding_norm
REVOKE EXECUTE ON FUNCTION matching_core.valid_embedding_norm(double precision[]) FROM staffmatch_runtime_missing_grant;
\endif

CREATE ROLE staffmatch_runtime_vault_grant LOGIN NOSUPERUSER NOBYPASSRLS PASSWORD :'runtime_password';
\set runtime_role staffmatch_runtime_vault_grant
\ir ../grants/production_runtime.sql

CREATE ROLE staffmatch_runtime_routing_grant LOGIN NOSUPERUSER NOBYPASSRLS PASSWORD :'runtime_password';
\set runtime_role staffmatch_runtime_routing_grant
\ir ../grants/production_runtime.sql
GRANT UPDATE (assigned_branch_ids) ON saas_control.tenant_user_roles TO staffmatch_runtime_routing_grant;

SELECT to_regprocedure(
    'matching_core.approve_ai_staging(text,uuid,uuid,bigint,jsonb,double precision[],double precision,text)'
) IS NOT NULL AS has_ai_approval \gset
\if :has_ai_approval
CREATE ROLE staffmatch_runtime_ai_source_grant LOGIN NOSUPERUSER NOBYPASSRLS PASSWORD :'runtime_password';
\set runtime_role staffmatch_runtime_ai_source_grant
\ir ../grants/production_runtime.sql
GRANT DELETE ON matching_core.job_orders TO staffmatch_runtime_ai_source_grant;

CREATE ROLE staffmatch_runtime_ai_staging_grant LOGIN NOSUPERUSER NOBYPASSRLS PASSWORD :'runtime_password';
\set runtime_role staffmatch_runtime_ai_staging_grant
\ir ../grants/production_runtime.sql
GRANT UPDATE (gate_status) ON matching_core.staff_ai_staging TO staffmatch_runtime_ai_staging_grant;

CREATE ROLE staffmatch_runtime_ai_execute_grant LOGIN NOSUPERUSER NOBYPASSRLS PASSWORD :'runtime_password';
\set runtime_role staffmatch_runtime_ai_execute_grant
\ir ../grants/production_runtime.sql
GRANT EXECUTE ON FUNCTION matching_core.approve_ai_staging(
    text, uuid, uuid, bigint, jsonb, double precision[], double precision, text
) TO staffmatch_runtime_ai_execute_grant;
\endif

DO $$
DECLARE
    reveal_rpc REGPROCEDURE := to_regprocedure('pii_vault.reveal_staff_contact(uuid,uuid,text,uuid)');
    authorizations REGCLASS := to_regclass('pii_vault.staff_reveal_authorizations');
    vault_grant_role NAME := 'staffmatch_runtime_vault_grant';
BEGIN
    IF has_schema_privilege('staffmatch_runtime', 'pii_vault', 'USAGE')
       OR has_table_privilege('staffmatch_runtime', 'pii_vault.staff_pii_identities', 'SELECT')
       OR (authorizations IS NOT NULL
           AND has_table_privilege('staffmatch_runtime', authorizations, 'SELECT,INSERT,UPDATE,DELETE'))
       OR (reveal_rpc IS NOT NULL AND has_function_privilege('staffmatch_runtime', reveal_rpc, 'EXECUTE')) THEN
        RAISE EXCEPTION 'Production runtime must not have access to the PII reveal fixture';
    END IF;

    -- The pre-011 fixture does not run the vault-grant regression.
    IF reveal_rpc IS NULL THEN
        RETURN;
    END IF;
    GRANT USAGE ON SCHEMA pii_vault TO staffmatch_runtime_vault_grant;

    IF NOT has_schema_privilege(vault_grant_role, 'pii_vault', 'USAGE')
       OR has_schema_privilege(vault_grant_role, 'pii_vault', 'CREATE')
       OR EXISTS (
           SELECT FROM pg_class WHERE relnamespace = 'pii_vault'::regnamespace
           AND relkind IN ('r', 'p', 'v', 'm', 'f')
           AND (has_table_privilege(vault_grant_role, oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
                OR has_any_column_privilege(vault_grant_role, oid, 'SELECT,INSERT,UPDATE,REFERENCES'))
       )
       OR EXISTS (
           SELECT FROM pg_proc WHERE pronamespace = 'pii_vault'::regnamespace
           AND has_function_privilege(vault_grant_role, oid, 'EXECUTE')
       ) THEN
        RAISE EXCEPTION 'Vault-grant fixture role must have only USAGE on the PII vault schema';
    END IF;
END;
$$;

INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids)
VALUES ('11111111-1111-1111-1111-111111111111', '00000000-0000-0000-0000-000000000099',
        '00000000-0000-0000-0000-000000000099', 'tenant_operator',
        ARRAY['b0000000-0000-0000-0000-000000000001']::uuid[]);

UPDATE matching_core.job_orders
SET start_date = '2026-10-10', workplace_id = 'f0000000-0000-0000-0000-000000000101',
    dispatch_permitted = true, minimum_shift_rest_hours = 11
WHERE order_id = 'cccccccc-0001-0001-0001-000000000001';

\if :has_indefinite_verifications
-- The allocation fixture's only eligible staff member must pass the verified individual cutoff exception.
WITH fixture AS (
    SELECT o.*, 'aaaaaaaa-0001-0001-0001-000000000001'::uuid AS staff_id,
           (transaction_timestamp() AT TIME ZONE 'Asia/Tokyo')::date AS legal_today
    FROM matching_core.job_orders o
    WHERE o.order_id = 'cccccccc-0001-0001-0001-000000000001'
), tenure AS (
    INSERT INTO contract_finance.staff_org_unit_tenures
        (tenant_id, staff_id, workplace_id, org_unit_id, org_unit_name, first_dispatch_start_date, individual_conflict_date)
    SELECT tenant_id, staff_id, workplace_id, org_unit_id, 'Fixture unit', (end_date - interval '3 years')::date, end_date
    FROM fixture
    RETURNING tenant_id, staff_id, org_unit_id
)
INSERT INTO contract_finance.staff_indefinite_employment_verifications
    (tenant_id, branch_id, staff_id, workplace_id, org_unit_id, evidence_id, valid_from, expires_on)
SELECT f.tenant_id, f.branch_id, f.staff_id, f.workplace_id, f.org_unit_id, gen_random_uuid(),
       LEAST(f.start_date, f.legal_today), GREATEST(f.end_date, f.legal_today) + 2
FROM fixture f JOIN tenure t USING (tenant_id, staff_id, org_unit_id);
\endif

-- An approved but unusable embedding must not fail the authenticated allocation.
INSERT INTO matching_core.job_order_ai_staging
    (tenant_id, order_id, source_revision, extracted_json, embedding_vec, schema_valid, confidence_score, gate_status)
SELECT o.tenant_id, o.order_id, o.revision, s.extracted_json, array_fill(1e308::float8, ARRAY[8]),
       s.schema_valid, s.confidence_score, s.gate_status
FROM matching_core.job_orders o
JOIN matching_core.job_order_ai_staging s USING (tenant_id, order_id)
WHERE o.order_id = 'cccccccc-0001-0001-0001-000000000001' AND s.source_revision = 1
ON CONFLICT (tenant_id, order_id, source_revision) DO UPDATE SET embedding_vec = EXCLUDED.embedding_vec
RETURNING source_revision AS fixture_job_ai_revision \gset

UPDATE matching_core.job_orders
SET branch_id = 'b0000000-0000-0000-0000-000000000002'
WHERE order_id = 'cccccccc-0001-0001-0001-000000000002';

-- Match the first order in all other eligibility inputs.
INSERT INTO industry_master.m_mhlw_occupations (
    occupation_cd, major_category_name, middle_category_name, minor_category_name,
    is_dispatch_prohibited, agreement_std_hourly_yen
) VALUES ('FIXTURE-PROHIBITED', 'Fixture', 'Fixture', 'Fixture', true, 2450);

INSERT INTO matching_core.job_orders (
    tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title,
    work_station_cd, occupation_cd, min_pay_rate, max_pay_rate, bill_rate,
    start_date, end_date, contract_days, required_qual_codes, search_query_text, workplace_id,
    dispatch_permitted, minimum_shift_rest_hours
)
SELECT o.tenant_id, 'cccccccc-0001-0001-0001-000000000003', o.branch_id, o.client_id, o.org_unit_id,
       'FIXTURE-PROHIBITED', 'Prohibited occupation fixture', o.work_station_cd,
       'FIXTURE-PROHIBITED', o.min_pay_rate, o.max_pay_rate, o.bill_rate,
       o.start_date, o.end_date, o.contract_days, o.required_qual_codes, o.search_query_text,
       o.workplace_id, o.dispatch_permitted, o.minimum_shift_rest_hours
FROM matching_core.job_orders o
WHERE o.order_id = 'cccccccc-0001-0001-0001-000000000001';

-- Branches 3 and 4 each yield 12,500 edges; branch 5 adds one more than branch 4.
-- Branch 6 adds one open, unverified order without adding any eligible edges.
-- Branch 7 yields 1,000,000 edges to exercise rejection without scoring.
INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids)
SELECT '11111111-1111-1111-1111-111111111111', user_id, user_id, 'tenant_operator', branches
FROM (VALUES
    ('00000000-0000-0000-0000-000000000094'::uuid, ARRAY['b0000000-0000-0000-0000-000000000007']::uuid[]),
    ('00000000-0000-0000-0000-000000000095'::uuid,
     ARRAY['b0000000-0000-0000-0000-000000000003', 'b0000000-0000-0000-0000-000000000004']::uuid[]),
    ('00000000-0000-0000-0000-000000000096'::uuid,
     ARRAY['b0000000-0000-0000-0000-000000000003', 'b0000000-0000-0000-0000-000000000005']::uuid[]),
    ('00000000-0000-0000-0000-000000000097'::uuid,
     ARRAY['b0000000-0000-0000-0000-000000000003', 'b0000000-0000-0000-0000-000000000004',
           'b0000000-0000-0000-0000-000000000006']::uuid[])
) AS fixture(user_id, branches);

INSERT INTO matching_core.job_orders (
    tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title,
    work_station_cd, occupation_cd, min_pay_rate, max_pay_rate, bill_rate,
    start_date, end_date, contract_days, required_qual_codes, search_query_text, workplace_id,
    dispatch_permitted, minimum_shift_rest_hours
)
SELECT o.tenant_id, md5(format('limit-order-%s-%s', fixture.branch_id, n))::uuid,
       fixture.branch_id, o.client_id, o.org_unit_id, format('LIMIT-JOB-%s', n),
       'Allocation boundary fixture', o.work_station_cd, o.occupation_cd,
       o.min_pay_rate, o.max_pay_rate, o.bill_rate, o.start_date, o.end_date, o.contract_days,
       ARRAY[CASE WHEN n = 1 THEN 'fixture-limit-special' ELSE 'fixture-limit-general' END],
       o.search_query_text, o.workplace_id, fixture.job_count = 500, o.minimum_shift_rest_hours
FROM matching_core.job_orders o
CROSS JOIN (VALUES
    ('b0000000-0000-0000-0000-000000000003'::uuid, 500),
    ('b0000000-0000-0000-0000-000000000004'::uuid, 500),
    ('b0000000-0000-0000-0000-000000000005'::uuid, 500),
    ('b0000000-0000-0000-0000-000000000006'::uuid, 1),
    ('b0000000-0000-0000-0000-000000000007'::uuid, 500)
) AS fixture(branch_id, job_count)
CROSS JOIN LATERAL generate_series(1, fixture.job_count) AS jobs(n)
WHERE o.order_id = 'cccccccc-0001-0001-0001-000000000001';

INSERT INTO matching_core.staff_profiles (
    tenant_id, staff_id, branch_id, display_code, masked_name, nearest_station_cd,
    station_walk_minutes, max_commute_minutes, desired_min_wage, available_from, verified_qual_codes,
    resume_search_text
)
SELECT s.tenant_id, md5(format('limit-staff-%s-%s', fixture.branch_id, n))::uuid,
       fixture.branch_id, format('LIMIT-STAFF-%s', n), 'Allocation boundary fixture',
       s.nearest_station_cd, s.station_walk_minutes, s.max_commute_minutes, s.desired_min_wage,
       s.available_from, CASE WHEN n <= fixture.general_count THEN ARRAY['fixture-limit-general', 'fixture-limit-special']
                             ELSE ARRAY['fixture-limit-special'] END,
       s.resume_search_text
FROM matching_core.staff_profiles s
CROSS JOIN (VALUES
    ('b0000000-0000-0000-0000-000000000003'::uuid, 25, 25),
    ('b0000000-0000-0000-0000-000000000004'::uuid, 25, 25),
    ('b0000000-0000-0000-0000-000000000005'::uuid, 26, 25),
    ('b0000000-0000-0000-0000-000000000007'::uuid, 2000, 2000)
) AS fixture(branch_id, staff_count, general_count)
CROSS JOIN LATERAL generate_series(1, fixture.staff_count) AS staff(n)
WHERE s.staff_id = 'aaaaaaaa-0001-0001-0001-000000000001';

\ir production_membership_fixture.sql
\if :production_runtime_fixture_unfenced
\else
\ir stamp_generation_fixture.sql

-- A reproducible scored shortlist uses both lexical evidence and a current published vector.
UPDATE matching_core.job_orders SET search_query_text = 'fixturehybrid'
WHERE order_id = 'd743ec31-5d0e-d886-4585-52f9f7ad5e6d';
UPDATE matching_core.staff_profiles SET resume_search_text = 'fixturehybrid'
WHERE branch_id = 'b0000000-0000-0000-0000-000000000003' AND display_code = 'LIMIT-STAFF-25';
INSERT INTO matching_core.job_order_ai_staging
    (tenant_id, order_id, source_revision, extracted_json, embedding_vec, schema_valid, confidence_score, gate_status)
SELECT tenant_id, order_id, revision, '{"contains_discriminatory_terms":false}',
       ARRAY[1.0, 0.0]::float8[], true, 0.95, 'auto_approved'
FROM matching_core.job_orders WHERE order_id = 'd743ec31-5d0e-d886-4585-52f9f7ad5e6d';
INSERT INTO matching_core.staff_ai_staging
    (tenant_id, staff_id, source_revision, extracted_json, embedding_vec, schema_valid, confidence_score, gate_status)
SELECT tenant_id, staff_id, revision, '{}', ARRAY[1.0, 0.0]::float8[], true, 0.95, 'auto_approved'
FROM matching_core.staff_profiles
WHERE branch_id = 'b0000000-0000-0000-0000-000000000003' AND display_code = 'LIMIT-STAFF-25';

-- A dedicated branch tests one more eligible candidate than a search can rank.
INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids)
VALUES ('11111111-1111-1111-1111-111111111111', '00000000-0000-0000-0000-000000000093',
        '00000000-0000-0000-0000-000000000093', 'tenant_operator',
        '{b0000000-0000-0000-0000-000000000008}'::uuid[]);

INSERT INTO matching_core.job_orders (
    tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title,
    work_station_cd, occupation_cd, min_pay_rate, max_pay_rate, bill_rate,
    start_date, end_date, contract_days, required_qual_codes, search_query_text, workplace_id,
    dispatch_permitted, minimum_shift_rest_hours
)
SELECT o.tenant_id, 'cccccccc-0001-0001-0001-000000000004', 'b0000000-0000-0000-0000-000000000008',
       o.client_id, o.org_unit_id, 'SEARCH-LIMIT-JOB', 'Search boundary fixture',
       o.work_station_cd, o.occupation_cd, o.min_pay_rate, o.max_pay_rate, o.bill_rate,
       o.start_date, o.end_date, o.contract_days, o.required_qual_codes, o.search_query_text,
       o.workplace_id, o.dispatch_permitted, o.minimum_shift_rest_hours
FROM matching_core.job_orders o
WHERE o.order_id = 'cccccccc-0001-0001-0001-000000000001';

INSERT INTO matching_core.staff_profiles (
    tenant_id, staff_id, branch_id, display_code, masked_name, nearest_station_cd,
    station_walk_minutes, max_commute_minutes, desired_min_wage, available_from, verified_qual_codes
)
SELECT s.tenant_id, md5('search-limit-staff-' || n)::uuid, 'b0000000-0000-0000-0000-000000000008',
       'SEARCH-LIMIT-STAFF-' || n, 'Search boundary fixture', s.nearest_station_cd,
       s.station_walk_minutes, s.max_commute_minutes, s.desired_min_wage, s.available_from, s.verified_qual_codes
FROM matching_core.staff_profiles s CROSS JOIN generate_series(1, 25001) AS staff(n)
WHERE s.staff_id = 'aaaaaaaa-0001-0001-0001-000000000001';

SELECT to_regprocedure(
    'matching_core.record_candidate_evaluation(uuid,uuid,uuid,bigint,text,text,text)'
) IS NOT NULL AS has_candidate_evaluation \gset
\if :has_candidate_evaluation
\set runtime_role staffmatch_runtime
\ir ../grants/production_evaluations.sql
BEGIN ISOLATION LEVEL REPEATABLE READ;
SET LOCAL app.current_tenant_id = '11111111-1111-1111-1111-111111111111';
SELECT matching_core.capture_candidate_score_snapshot(
    '11111111-1111-1111-1111-111111111111', 'f8000000-0000-0000-0000-000000000001',
    'cccccccc-0001-0001-0001-000000000001', 'aaaaaaaa-0001-0001-0001-000000000001',
    '00000000-0000-0000-0000-000000000099', 1, 'shared');
COMMIT;
\endif
\unset has_candidate_evaluation
\endif
\unset production_runtime_fixture_unfenced
