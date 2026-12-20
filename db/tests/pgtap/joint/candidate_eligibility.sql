\set ON_ERROR_STOP on
\set tenant '11111111-1111-1111-1111-111111111111'
\set actor '00000000-0000-0000-0000-000000000089'
\set client 'f0000000-0000-0000-0000-000000000089'
\set base_date '2028-04-01'
\setenv STAFFMATCH_PRODUCTION_CANDIDATE_FILE :production_candidate_file
\set oracle `jq -cse 'if length == 1 and (.[0] | type == "array" and length == 136) then .[0] else error("expected 136 production candidate cases") end' -- "$STAFFMATCH_PRODUCTION_CANDIDATE_FILE"`
\setenv STAFFMATCH_PRODUCTION_CANDIDATE_FILE

BEGIN;
SELECT plan(140);
CREATE TEMP TABLE candidate_vectors (
    case_id INTEGER PRIMARY KEY, status TEXT NOT NULL, staff_status TEXT NOT NULL,
    available_day INTEGER NOT NULL, has_route BOOLEAN NOT NULL, commute_limit SMALLINT NOT NULL,
    desired_wage INTEGER NOT NULL, max_pay INTEGER NOT NULL, regional_wage INTEGER NOT NULL,
    wage_effective_day INTEGER NOT NULL, min_pay INTEGER NOT NULL, required TEXT[] NOT NULL,
    verified TEXT[] NOT NULL, expected BOOLEAN NOT NULL,
    UNIQUE (status, staff_status, available_day, has_route, commute_limit, desired_wage,
        max_pay, regional_wage, wage_effective_day, min_pay, required, verified)
);
INSERT INTO candidate_vectors
SELECT * FROM jsonb_populate_recordset(NULL::candidate_vectors, :'oracle'::jsonb);
\unset oracle
SELECT is(count(*), 136::bigint, 'All production candidate inputs are distinct') FROM candidate_vectors;

CREATE TEMP TABLE candidate_cases AS
SELECT v.*,
    md5('tap-candidate-branch/' || case_id)::uuid AS branch_id,
    md5('tap-candidate-staff/' || case_id)::uuid AS staff_id,
    md5('tap-candidate-order/' || case_id)::uuid AS order_id,
    md5('tap-candidate-workplace/' || case_id)::uuid AS workplace_id
FROM candidate_vectors v;

INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids)
SELECT :'tenant', :'actor', :'actor', 'tenant_operator', array_agg(branch_id) FROM candidate_cases;

INSERT INTO industry_master.m_jis_prefectures
    (pref_cd, pref_name, region_block, current_min_hourly_wage, min_wage_effective_date)
VALUES ('95', 'Current', 'Fixture region', 1163, :'base_date'),
       ('96', 'Not yet effective', 'Fixture region', 1163, :'base_date'::date + 1),
       ('97', 'No recorded minimum', 'Fixture region', 0, :'base_date');
INSERT INTO industry_master.m_jis_municipalities
    (municipality_cd, pref_cd, municipality_name, centroid_lat, centroid_lon)
VALUES ('95001', '95', 'Current', 0, 0), ('96001', '96', 'Future', 0, 0), ('97001', '97', 'No wage', 0, 0);
INSERT INTO industry_master.m_rail_stations
    (station_cd, station_name, line_name, operator_name, municipality_cd, station_lat, station_lon)
VALUES ('ST-TAP-NO-ROUTE', 'Unconnected fixture', 'Fixture line', 'Fixture operator', '95001', 0, 0);
INSERT INTO industry_master.m_mhlw_occupations
    (occupation_cd, major_category_name, middle_category_name, minor_category_name,
     is_dispatch_prohibited, agreement_std_hourly_yen)
VALUES ('TAP-CANDIDATE', 'Fixture category', 'Fixture group', 'Fixture occupation', false, 1400);
INSERT INTO contract_finance.client_workplaces
    (tenant_id, workplace_id, client_company_id, workplace_name, municipality_cd, office_conflict_date)
SELECT :'tenant', workplace_id, :'client', 'Candidate workplace fixture',
       CASE WHEN regional_wage = 0 THEN '97001' WHEN wage_effective_day > 0 THEN '96001' ELSE '95001' END,
       DATE '2030-01-01'
FROM candidate_cases;

INSERT INTO matching_core.staff_profiles
    (tenant_id, staff_id, branch_id, display_code, masked_name, nearest_station_cd, station_walk_minutes,
     max_commute_minutes, desired_min_wage, availability_status, available_from, verified_qual_codes)
SELECT :'tenant', staff_id, branch_id, 'TAP-CANDIDATE-' || case_id, 'Masked fixture',
       CASE WHEN has_route THEN 'ST-SHINJUKU' ELSE 'ST-TAP-NO-ROUTE' END, 6,
       commute_limit, desired_wage, staff_status, :'base_date'::date + available_day, verified
FROM candidate_cases;
INSERT INTO matching_core.job_orders
    (tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title, work_station_cd, occupation_cd,
     min_pay_rate, max_pay_rate, bill_rate, start_date, end_date, contract_days, status, workplace_id,
     dispatch_permitted, minimum_shift_rest_hours, required_qual_codes)
SELECT :'tenant', order_id, branch_id, :'client', branch_id, 'TAP-CANDIDATE-' || case_id, 'Fixture job',
       'ST-TOKYO', 'TAP-CANDIDATE', min_pay, max_pay, 2000, :'base_date', :'base_date'::date + 30, 31,
       status, workplace_id, true, 11, required
FROM candidate_cases;

SELECT throws_ok(
    $$UPDATE matching_core.job_orders SET headcount_limit = 0 WHERE job_code = 'TAP-CANDIDATE-0'$$,
    '23514', NULL, 'The production schema rejects orders without a positive slot capacity');

CREATE ROLE staffmatch_pgtap_candidate NOLOGIN NOSUPERUSER NOBYPASSRLS;
\set runtime_role staffmatch_pgtap_candidate
\ir ../../../grants/production_runtime.sql
GRANT SELECT ON candidate_cases TO staffmatch_pgtap_candidate;

SET LOCAL ROLE staffmatch_pgtap_candidate;
SET LOCAL app.current_tenant_id = :'tenant';
SET LOCAL app.placement_generation = '1';
SET LOCAL app.current_stamp_id = 'shared';
SET LOCAL app.user_id = :'actor';
SET LOCAL app."current_role" = 'Operator';
SELECT ok(current_user = 'staffmatch_pgtap_candidate'
    AND row_security_active('matching_core.job_orders')
    AND row_security_active('matching_core.staff_profiles')
    AND row_security_active('contract_finance.client_workplaces'),
    'Actual scored edges are compared under restricted production grants');

SELECT is(EXISTS (
    SELECT FROM matching_core.verified_dispatch_edges(:'tenant', c.branch_id, :'actor', ARRAY[c.order_id]) e
    WHERE e.order_id = c.order_id AND e.staff_id = c.staff_id
), c.expected, format('Candidate %s: state, applicable wage, qualifications, availability, and commute', c.case_id))
FROM candidate_cases c ORDER BY c.case_id;

SELECT results_eq(
    format($query$
        SELECT c.case_id FROM candidate_cases c
        CROSS JOIN LATERAL matching_core.eligible_candidate_pairs(
            %1$L, c.branch_id,
            matching_core.verified_dispatch_order_ids(%1$L, c.branch_id, ARRAY[c.order_id]) || ARRAY[c.staff_id]
        ) e
        WHERE e.order_id = c.order_id AND e.staff_id = c.staff_id
        ORDER BY c.case_id
    $query$, :'tenant'),
    'SELECT case_id FROM candidate_cases WHERE expected ORDER BY case_id',
    'Multi-order shortlist preserves the Lean candidate cases and does not duplicate matches'
);
RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
