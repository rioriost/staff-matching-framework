\set ON_ERROR_STOP on
\set tenant '11111111-1111-1111-1111-111111111111'
\set branch 'b0000000-0000-0000-0000-000000000019'
\set actor '00000000-0000-0000-0000-000000000074'
\set client 'd0000000-0000-0000-0000-000000000074'
\set workplace 'e0000000-0000-0000-0000-000000000074'
\set cutoff_workplace 'e0000000-0000-0000-0000-000000000075'
\set base_date '2028-02-01'
\setenv STAFFMATCH_JOINT_SHORT_DISPATCH_FILE :joint_short_dispatch_file
\set oracle `jq -cse 'if length == 1 and .[0].schema_version == 1 and .[0].case_count == 448 then .[0].cases else error("expected one version-1 short-dispatch oracle with 448 cases") end' -- "$STAFFMATCH_JOINT_SHORT_DISPATCH_FILE"`
\setenv STAFFMATCH_JOINT_SHORT_DISPATCH_FILE

BEGIN;
SELECT plan(455);

CREATE TEMP TABLE short_dispatch_vectors (
    case_id INTEGER PRIMARY KEY, start_day INTEGER, end_day INTEGER, recorded_days INTEGER NOT NULL,
    occupation_exempt BOOLEAN NOT NULL, worker_eligible BOOLEAN NOT NULL, worker_verified BOOLEAN NOT NULL,
    expected_eligible BOOLEAN NOT NULL,
    UNIQUE NULLS NOT DISTINCT (start_day, end_day, recorded_days, occupation_exempt, worker_eligible, worker_verified)
);
INSERT INTO short_dispatch_vectors SELECT *
FROM jsonb_populate_recordset(NULL::short_dispatch_vectors, :'oracle'::jsonb);
\unset oracle
SELECT is(count(*), 448::bigint, 'All distinct short-dispatch vectors loaded') FROM short_dispatch_vectors;

CREATE TEMP TABLE short_dispatch_cases AS
WITH cases AS (
    SELECT v.*, v.expected_eligible AS expected_scored, NULL::text AS blocked_reason
    FROM short_dispatch_vectors v
    UNION ALL
    SELECT scenario.case_id, 0, 29, 30, true, true, true, true, false, scenario.reason
    FROM (VALUES (-1, 'order not permitted'), (-2, 'occupation prohibited'), (-3, 'workplace cutoff'),
                 (-4, 'below minimum wage'), (-5, 'insufficient rest')) AS scenario(case_id, reason)
)
SELECT c.*,
       md5('tap-short-dispatch-order/' || c.case_id)::uuid AS order_id,
       md5('tap-short-dispatch-org/' || c.case_id)::uuid AS org_unit_id,
       md5('tap-short-dispatch-staff/' || c.worker_eligible || '/' || c.worker_verified)::uuid AS staff_id,
       COALESCE(:'base_date'::date + start_day, '-infinity'::date) AS start_date,
       COALESCE(:'base_date'::date + end_day, 'infinity'::date) AS end_date
FROM cases c;

INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids)
VALUES (:'tenant', :'actor', :'actor', 'tenant_operator', ARRAY[:'branch'::uuid]);

INSERT INTO industry_master.m_jis_prefectures
    (pref_cd, pref_name, region_block, current_min_hourly_wage, min_wage_effective_date)
VALUES ('98', 'Short-dispatch test prefecture', 'Fixture region', 1163, DATE '2028-01-01');
INSERT INTO industry_master.m_jis_municipalities
    (municipality_cd, pref_cd, municipality_name, centroid_lat, centroid_lon)
VALUES ('98001', '98', 'Short-dispatch test municipality', 0, 0);
INSERT INTO industry_master.m_mhlw_occupations
    (occupation_cd, major_category_name, middle_category_name, minor_category_name,
     is_dispatch_prohibited, is_day_dispatch_exempt, agreement_std_hourly_yen)
SELECT occupation_cd, 'Fixture category', 'Fixture group', 'Fixture occupation', prohibited, exempt, 1400
FROM (VALUES ('TAP-TERM-N', false, false), ('TAP-TERM-E', false, true), ('TAP-TERM-X', true, true))
    AS occupation(occupation_cd, prohibited, exempt);

INSERT INTO contract_finance.client_workplaces
    (tenant_id, workplace_id, client_company_id, workplace_name, municipality_cd, office_conflict_date)
VALUES (:'tenant', :'workplace', :'client', 'Short-dispatch test workplace', '98001', DATE '2030-01-01'),
       (:'tenant', :'cutoff_workplace', :'client', 'Short-dispatch cutoff workplace', '98001', :'base_date'::date + 29);

-- A non-finite availability start keeps that unrelated join from hiding a malformed order start.
INSERT INTO matching_core.staff_profiles
    (tenant_id, staff_id, branch_id, display_code, masked_name, nearest_station_cd, station_walk_minutes,
     max_commute_minutes, desired_min_wage, availability_status, available_from,
     day_dispatch_exception_eligible, day_dispatch_exception_verified, resume_search_text)
SELECT DISTINCT :'tenant'::uuid, staff_id, :'branch'::uuid, 'TAP-TERM-' || staff_id,
       'Masked fixture', 'ST-SHINJUKU', 6, 60, 800, 'available', '-infinity'::date,
       worker_eligible, worker_verified, 'fixture'
FROM short_dispatch_cases;

INSERT INTO matching_core.job_orders
    (tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title, work_station_cd, occupation_cd,
     min_pay_rate, max_pay_rate, bill_rate, start_date, end_date, contract_days, status, workplace_id,
     dispatch_permitted, minimum_shift_rest_hours, search_query_text)
SELECT :'tenant', order_id, :'branch', :'client', org_unit_id, 'TAP-TERM-' || case_id, 'Fixture job',
       'ST-TOKYO', CASE WHEN blocked_reason = 'occupation prohibited' THEN 'TAP-TERM-X'
                        WHEN occupation_exempt THEN 'TAP-TERM-E' ELSE 'TAP-TERM-N' END,
       CASE WHEN blocked_reason = 'below minimum wage' THEN 1162 ELSE 1163 END,
       1450, 2000, start_date, end_date, recorded_days, 'open',
       CASE WHEN blocked_reason = 'workplace cutoff' THEN :'cutoff_workplace' ELSE :'workplace' END::uuid,
       blocked_reason IS DISTINCT FROM 'order not permitted',
       CASE WHEN blocked_reason = 'insufficient rest' THEN 10 ELSE 11 END,
       'fixture'
FROM short_dispatch_cases;

CREATE ROLE staffmatch_pgtap_short_dispatch NOLOGIN NOSUPERUSER NOBYPASSRLS;
\set runtime_role staffmatch_pgtap_short_dispatch
\ir ../../../grants/production_runtime.sql
GRANT SELECT ON short_dispatch_cases TO staffmatch_pgtap_short_dispatch;

SET LOCAL ROLE staffmatch_pgtap_short_dispatch;
SET LOCAL app.current_tenant_id = :'tenant';
SET LOCAL app.placement_generation = '1';
SET LOCAL app.current_stamp_id = 'shared';
SET LOCAL app.user_id = :'actor';
SET LOCAL app."current_role" = 'Operator';
SELECT ok(current_user = 'staffmatch_pgtap_short_dispatch'
    AND row_security_active('matching_core.job_orders')
    AND row_security_active('matching_core.staff_profiles')
    AND row_security_active('contract_finance.client_workplaces'),
    'Short-dispatch comparisons run under the restricted production grants');

WITH requested AS (
    SELECT array_agg(order_id ORDER BY case_id) AS order_ids FROM short_dispatch_cases
), pairs AS (
    SELECT p.order_id, p.staff_id FROM requested r
    CROSS JOIN LATERAL matching_core.eligible_candidate_pairs(:'tenant', :'branch', r.order_ids) p
), edges AS (
    SELECT e.order_id, e.staff_id FROM requested r
    CROSS JOIN LATERAL matching_core.verified_dispatch_edges(:'tenant', :'branch', :'actor', r.order_ids) e
)
SELECT is(
    ARRAY[p.order_id IS NOT NULL, e.order_id IS NOT NULL],
    ARRAY[c.expected_eligible, c.expected_scored],
    format('Short dispatch case %s (%s; %s to %s; reported=%s; occupation=%s; worker=%s/%s)',
           c.case_id, COALESCE(c.blocked_reason, 'duration and exceptions'), c.start_date, c.end_date,
           c.recorded_days, c.occupation_exempt, c.worker_eligible, c.worker_verified))
FROM short_dispatch_cases c
LEFT JOIN pairs p USING (order_id, staff_id)
LEFT JOIN edges e USING (order_id, staff_id)
ORDER BY c.case_id;

RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
