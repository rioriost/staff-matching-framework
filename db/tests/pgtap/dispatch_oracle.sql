\set tenant '11111111-1111-1111-1111-111111111111'
\set branch 'b0000000-0000-0000-0000-000000000017'
\set other_branch 'b0000000-0000-0000-0000-000000000018'
\set other_branch_order 'c0000000-0000-0000-0000-000000000018'
\set staff 'aaaaaaaa-0001-0001-0001-000000000072'
\set client 'd0000000-0000-0000-0000-000000000072'
\set start_date '2027-12-02'
\set oracle `jq -ce '{labor_vectors_count, labor_vectors}' contracts/lean-oracle-vectors.json`

BEGIN;
SELECT plan(99);

CREATE TEMP TABLE dispatch_oracle_vectors AS
SELECT * FROM jsonb_to_recordset(:'oracle'::jsonb -> 'labor_vectors') AS v(
    case_id integer, dispatch_end_day integer, org_conflict_day integer, ind_conflict_day integer,
    is_indefinite boolean, offered_wage integer, min_wage integer, rest_hours integer, expected_feasible boolean
);
SELECT is(count(*), (:'oracle'::jsonb ->> 'labor_vectors_count')::bigint, 'Labor vector count matches the oracle manifest')
FROM dispatch_oracle_vectors;
-- The production dispatch gates have no verified indefinite-employment input.
SELECT is(count(*), 29::bigint, 'Indefinite-employment vectors are excluded from this fixed-term test')
FROM dispatch_oracle_vectors WHERE is_indefinite;

CREATE TEMP TABLE dispatch_oracle_cases AS
SELECT v.*, md5('tap-dispatch-order-' || case_id)::uuid AS order_id,
       md5('tap-dispatch-workplace-' || case_id)::uuid AS workplace_id,
       md5('tap-dispatch-org-unit-' || case_id)::uuid AS org_unit_id,
       :'start_date'::date + dispatch_end_day AS end_date,
       :'start_date'::date + org_conflict_day AS office_conflict_date,
       :'start_date'::date + ind_conflict_day AS individual_conflict_date
FROM dispatch_oracle_vectors v WHERE is_indefinite IS FALSE;
ALTER TABLE dispatch_oracle_cases ADD PRIMARY KEY (case_id);
SELECT is(count(DISTINCT (dispatch_end_day, org_conflict_day, ind_conflict_day, offered_wage, min_wage, rest_hours)),
          92::bigint, 'The oracle contains 92 distinct fixed-term inputs')
FROM dispatch_oracle_cases;
SELECT ok(
    EXISTS (SELECT 1 FROM dispatch_oracle_cases WHERE dispatch_end_day + 1 = 31 AND end_date = DATE '2028-01-01')
    AND EXISTS (SELECT 1 FROM dispatch_oracle_cases WHERE end_date = DATE '2028-02-29'),
    'The concrete date adapter exercises a 31-day term through New Year and a term through leap day'
);

-- Map day zero to order start and make the oracle's regional floor effective that day.
INSERT INTO industry_master.m_jis_prefectures
    (pref_cd, pref_name, region_block, current_min_hourly_wage, min_wage_effective_date)
SELECT DISTINCT '99', 'Fixture prefecture', 'Fixture region', min_wage, :'start_date'::date
FROM dispatch_oracle_cases;
INSERT INTO industry_master.m_jis_municipalities
    (municipality_cd, pref_cd, municipality_name, centroid_lat, centroid_lon)
VALUES ('99001', '99', 'Fixture municipality', 0, 0);

-- A dedicated branch and staff fixture keep unrelated candidate gates from masking the oracle result.
INSERT INTO matching_core.staff_profiles
    (tenant_id, staff_id, branch_id, display_code, masked_name, nearest_station_cd,
     station_walk_minutes, max_commute_minutes, desired_min_wage, availability_status,
     available_from, verified_qual_codes, recent_1yr_direct_employer_ids,
     day_dispatch_exception_eligible, day_dispatch_exception_verified)
VALUES (:'tenant', :'staff', :'branch', 'TAP-DISPATCH', 'Masked fixture', 'ST-SHINJUKU',
        6, 60, 800, 'available', :'start_date', '{}', '{}', false, false);

INSERT INTO contract_finance.client_workplaces
    (tenant_id, workplace_id, client_company_id, workplace_name, municipality_cd, office_conflict_date)
SELECT :'tenant', workplace_id, :'client', 'Fixture workplace', '99001', office_conflict_date
FROM dispatch_oracle_cases;
-- The shorter orders are renewals near the recorded cutoff, not the start of the worker's tenure.
INSERT INTO contract_finance.staff_org_unit_tenures
    (tenant_id, staff_id, workplace_id, org_unit_id, org_unit_name, first_dispatch_start_date,
     individual_conflict_date, is_indefinite_employment)
SELECT :'tenant', :'staff', workplace_id, org_unit_id, 'Fixture unit',
       LEAST(:'start_date'::date, (individual_conflict_date - INTERVAL '3 years')::date),
       individual_conflict_date, false
FROM dispatch_oracle_cases;
-- Inclusive terms stay within the ordinary (31+ days) dispatch path, including New Year's Day and leap day.
INSERT INTO matching_core.job_orders
    (tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title, work_station_cd, occupation_cd,
     min_pay_rate, max_pay_rate, bill_rate, start_date, end_date, contract_days, required_qual_codes, status,
     workplace_id, dispatch_permitted, minimum_shift_rest_hours)
SELECT :'tenant', order_id, :'branch', :'client', org_unit_id, 'TAP-DISPATCH-' || case_id, 'Fixture job',
       'ST-TOKYO', 'ISCO-4120', offered_wage, offered_wage, 2000, :'start_date',
       end_date, dispatch_end_day + 1, '{}', 'open', workplace_id, true, rest_hours
FROM dispatch_oracle_cases;

-- Copy a feasible order into another branch of the same tenant.
SELECT order_id AS same_branch_order
FROM dispatch_oracle_cases WHERE expected_feasible ORDER BY case_id LIMIT 1
\gset
INSERT INTO matching_core.job_orders
    (tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title, work_station_cd, occupation_cd,
     min_pay_rate, max_pay_rate, bill_rate, start_date, end_date, contract_days, required_qual_codes, status,
     workplace_id, dispatch_permitted, minimum_shift_rest_hours)
SELECT tenant_id, :'other_branch_order', :'other_branch', client_id, org_unit_id, 'TAP-DISPATCH-OTHER-BRANCH',
       title, work_station_cd, occupation_cd, min_pay_rate, max_pay_rate, bill_rate, start_date, end_date,
       contract_days, required_qual_codes, status, workplace_id, dispatch_permitted, minimum_shift_rest_hours
FROM matching_core.job_orders
WHERE tenant_id = :'tenant' AND order_id = :'same_branch_order';

CREATE ROLE staffmatch_pgtap_dispatch_oracle NOLOGIN NOSUPERUSER NOBYPASSRLS;
GRANT USAGE ON SCHEMA public, matching_core, contract_finance, industry_master TO staffmatch_pgtap_dispatch_oracle;
GRANT SELECT ON dispatch_oracle_cases, matching_core.job_orders, matching_core.staff_profiles,
    contract_finance.client_workplaces, contract_finance.staff_org_unit_tenures,
    industry_master.m_jis_prefectures, industry_master.m_jis_municipalities,
    industry_master.m_mhlw_occupations, industry_master.m_station_travel_matrix TO staffmatch_pgtap_dispatch_oracle;
GRANT EXECUTE ON FUNCTION matching_core.verified_dispatch_order_ids(uuid, uuid, uuid[]),
    matching_core.eligible_candidate_pairs(uuid, uuid, uuid[]) TO staffmatch_pgtap_dispatch_oracle;

SET LOCAL ROLE staffmatch_pgtap_dispatch_oracle;
SET LOCAL app.current_tenant_id = :'tenant';
SET LOCAL app.branch_id = :'branch';
SET LOCAL app."current_role" = 'Operator';

SELECT ok(
    current_user = 'staffmatch_pgtap_dispatch_oracle'
    AND row_security_active('matching_core.job_orders')
    AND row_security_active('matching_core.staff_profiles')
    AND row_security_active('contract_finance.client_workplaces')
    AND row_security_active('contract_finance.staff_org_unit_tenures'),
    'The dispatch differential runs under the restricted role with source-table RLS active'
);

SELECT is(
    EXISTS (
        SELECT 1 FROM matching_core.eligible_candidate_pairs(
            :'tenant', :'branch', matching_core.verified_dispatch_order_ids(:'tenant', :'branch', ARRAY[c.order_id])
        ) e WHERE e.order_id = c.order_id AND e.staff_id = :'staff'
    ),
    c.expected_feasible,
    format('Fixed-term case %s: end=%s (%s days), workplace cutoff=%s, individual cutoff=%s, wage=%s/%s, rest=%s h',
           c.case_id, c.end_date, c.dispatch_end_day + 1, c.office_conflict_date,
           c.individual_conflict_date, c.offered_wage, c.min_wage, c.rest_hours)
)
FROM dispatch_oracle_cases c ORDER BY c.case_id;

SELECT is(
    (SELECT branch_id FROM matching_core.job_orders WHERE tenant_id = :'tenant' AND order_id = :'other_branch_order'),
    :'other_branch'::uuid,
    'The same-tenant order in a different branch is visible under RLS'
);

-- Call the pair helper directly: the verified order preflight already filters by branch.
SELECT is(
    (SELECT array_agg(e.order_id ORDER BY e.order_id)
     FROM matching_core.eligible_candidate_pairs(
         :'tenant', :'branch', ARRAY[:'same_branch_order'::uuid, :'other_branch_order'::uuid]
     ) e WHERE e.staff_id = :'staff'),
    ARRAY[:'same_branch_order'::uuid],
    'Candidate pairs exclude orders outside the requested branch'
);

RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
