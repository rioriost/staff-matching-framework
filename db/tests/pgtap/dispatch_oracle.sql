\set ON_ERROR_STOP on
\set tenant '11111111-1111-1111-1111-111111111111'
\set other_tenant '22222222-2222-2222-2222-222222222222'
\set branch 'b0000000-0000-0000-0000-000000000017'
\set other_branch 'b0000000-0000-0000-0000-000000000018'
\set other_branch_order 'c0000000-0000-0000-0000-000000000018'
\set actor '00000000-0000-0000-0000-000000000072'
\set single_branch_actor '00000000-0000-0000-0000-000000000073'
\set staff 'aaaaaaaa-0001-0001-0001-000000000072'
\set client 'd0000000-0000-0000-0000-000000000072'
\set start_date '2027-12-02'
\if :{?joint_dispatch_cases_file}
\setenv STAFFMATCH_JOINT_DISPATCH_CASES_FILE :joint_dispatch_cases_file
\set oracle `jq -cse 'if length == 1 then .[0] else error("expected one JSON document") end' -- "$STAFFMATCH_JOINT_DISPATCH_CASES_FILE"`
\setenv STAFFMATCH_JOINT_DISPATCH_CASES_FILE
\set fixed_term_count 2592
\set indefinite_count 2592
\else
\set oracle `jq -ce '{labor_vectors_count, labor_vectors}' contracts/lean-oracle-vectors.json`
\set fixed_term_count 92
\set indefinite_count 29
\endif

BEGIN;
SET LOCAL statement_timeout = '90s';
SELECT plan(:fixed_term_count + :indefinite_count + 27);
SELECT (transaction_timestamp() AT TIME ZONE 'Asia/Tokyo')::date AS legal_today \gset

CREATE TEMP TABLE dispatch_oracle_vectors (
    case_id integer PRIMARY KEY, dispatch_end_day integer NOT NULL, org_conflict_day integer NOT NULL,
    ind_conflict_day integer NOT NULL, is_indefinite boolean NOT NULL, offered_wage integer NOT NULL,
    min_wage integer NOT NULL, rest_hours integer NOT NULL, expected_feasible boolean NOT NULL,
    UNIQUE (dispatch_end_day, org_conflict_day, ind_conflict_day, is_indefinite, offered_wage, min_wage, rest_hours)
);
INSERT INTO dispatch_oracle_vectors
SELECT * FROM jsonb_to_recordset(:'oracle'::jsonb -> 'labor_vectors') AS v(
    case_id integer, dispatch_end_day integer, org_conflict_day integer, ind_conflict_day integer,
    is_indefinite boolean, offered_wage integer, min_wage integer, rest_hours integer, expected_feasible boolean
);
SELECT is(count(*), (:'oracle'::jsonb ->> 'labor_vectors_count')::bigint, 'Labor vector count matches the oracle manifest')
FROM dispatch_oracle_vectors;
\unset oracle
SELECT is(count(*), :indefinite_count::bigint, 'Indefinite-employment vectors require trusted verification')
FROM dispatch_oracle_vectors WHERE is_indefinite;
SELECT results_eq(
    'SELECT case_id FROM dispatch_oracle_vectors ORDER BY case_id',
    format('SELECT generate_series(0, %s)', :fixed_term_count + :indefinite_count - 1),
    'Labor oracle IDs are contiguous'
);

SELECT case_id AS known_exception_id FROM dispatch_oracle_vectors
WHERE is_indefinite AND dispatch_end_day = 1094 AND org_conflict_day = 1095
  AND ind_conflict_day = 1094 AND offered_wage = 1163 AND min_wage = 1163 AND rest_hours = 11
\gset

CREATE TEMP TABLE dispatch_oracle_cases AS
WITH cases AS (
    SELECT v.*, NULL::text AS rejected_evidence, :'start_date'::date AS start_date
    FROM dispatch_oracle_vectors v
    UNION ALL
    -- Reuse the otherwise feasible case that ends exactly on the individual cutoff.
    SELECT f.case_id, CASE WHEN f.label = 'short dispatch' THEN 29 ELSE v.dispatch_end_day END,
           CASE WHEN f.label = 'short dispatch' THEN 30 ELSE v.org_conflict_day END,
           CASE WHEN f.label = 'short dispatch' THEN 29 ELSE v.ind_conflict_day END,
           true, v.offered_wage, v.min_wage, v.rest_hours, false, f.label,
           CASE f.label
               WHEN 'expired' THEN :'legal_today'::date - v.dispatch_end_day - 1
               WHEN 'not yet effective' THEN :'legal_today'::date + 1
               WHEN 'started after order start' THEN :'legal_today'::date - 1
               WHEN 'expires on order end' THEN :'legal_today'::date
               ELSE :'start_date'::date
           END
    FROM dispatch_oracle_vectors v
    CROSS JOIN (VALUES (-1, 'absent'), (-2, 'expired'), (-3, 'not yet effective'),
        (-4, 'future verification'), (-5, 'revoked'), (-6, 'wrong branch'),
        (-7, 'wrong tenant'), (-8, 'wrong workplace'), (-9, 'started after order start'),
        (-10, 'expires on order end'), (-11, 'short dispatch')) AS f(case_id, label)
    WHERE v.case_id = :known_exception_id
)
SELECT c.*, md5('tap-dispatch-order-' || case_id)::uuid AS order_id,
       md5('tap-dispatch-workplace-' || case_id)::uuid AS workplace_id,
       md5('tap-dispatch-org-unit-' || case_id)::uuid AS org_unit_id,
       start_date + dispatch_end_day AS end_date,
       start_date + org_conflict_day AS office_conflict_date,
       start_date + ind_conflict_day AS individual_conflict_date
FROM cases c;
ALTER TABLE dispatch_oracle_cases ADD PRIMARY KEY (case_id);
SELECT is(count(*), :fixed_term_count::bigint, 'Fixed-term vectors do not require employment verification')
FROM dispatch_oracle_cases WHERE is_indefinite IS FALSE;
SELECT ok(
    EXISTS (SELECT 1 FROM dispatch_oracle_cases WHERE dispatch_end_day + 1 = 31 AND end_date = DATE '2028-01-01')
    AND EXISTS (SELECT 1 FROM dispatch_oracle_cases WHERE end_date = DATE '2028-02-29'),
    'The concrete date adapter exercises a 31-day term through New Year and a term through leap day'
);

CREATE TEMP TABLE dispatch_oracle_regions AS
SELECT min_wage, (90 + row_number() OVER (ORDER BY min_wage))::text AS pref_cd, min(start_date) AS effective_from
FROM dispatch_oracle_cases GROUP BY min_wage;
INSERT INTO industry_master.m_jis_prefectures
    (pref_cd, pref_name, region_block, current_min_hourly_wage, min_wage_effective_date)
SELECT pref_cd, 'Fixture prefecture', 'Fixture region', min_wage, effective_from
FROM dispatch_oracle_regions;
INSERT INTO industry_master.m_jis_municipalities
    (municipality_cd, pref_cd, municipality_name, centroid_lat, centroid_lon)
SELECT pref_cd || '001', pref_cd, 'Fixture municipality', 0, 0
FROM dispatch_oracle_regions;

-- A dedicated branch and staff fixture keep unrelated candidate gates from masking the oracle result.
INSERT INTO matching_core.staff_profiles
    (tenant_id, staff_id, branch_id, display_code, masked_name, nearest_station_cd,
     station_walk_minutes, max_commute_minutes, desired_min_wage, availability_status,
     available_from, verified_qual_codes, recent_1yr_direct_employer_ids,
     day_dispatch_exception_eligible, day_dispatch_exception_verified, resume_search_text)
SELECT tenant, :'staff', :'branch', 'TAP-DISPATCH', 'Masked fixture', 'ST-SHINJUKU',
       6, 60, 800, 'available', (SELECT min(start_date) FROM dispatch_oracle_cases), '{}', '{}', false, false, 'fixture'
FROM (VALUES (:'tenant'::uuid), (:'other_tenant'::uuid)) AS fixture(tenant);

INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids)
VALUES (:'tenant', :'actor', :'actor', 'tenant_operator', ARRAY[:'branch'::uuid, :'other_branch'::uuid]),
       (:'tenant', :'single_branch_actor', :'single_branch_actor', 'tenant_operator', ARRAY[:'branch'::uuid]);

INSERT INTO contract_finance.client_workplaces
    (tenant_id, workplace_id, client_company_id, workplace_name, municipality_cd, office_conflict_date)
SELECT :'tenant', workplace_id, :'client', 'Fixture workplace', pref_cd || '001', office_conflict_date
FROM dispatch_oracle_cases JOIN dispatch_oracle_regions USING (min_wage);
-- The shorter orders are renewals near the recorded cutoff, not the start of the worker's tenure.
INSERT INTO contract_finance.staff_org_unit_tenures
    (tenant_id, staff_id, workplace_id, org_unit_id, org_unit_name, first_dispatch_start_date,
     individual_conflict_date, is_indefinite_employment)
SELECT scope.tenant, :'staff', workplace_id, org_unit_id, 'Fixture unit',
       LEAST(start_date, (individual_conflict_date - INTERVAL '3 years')::date),
       individual_conflict_date, is_indefinite AND case_id <> :known_exception_id
FROM dispatch_oracle_cases
CROSS JOIN LATERAL (
    SELECT :'tenant'::uuid AS tenant
    UNION ALL SELECT :'other_tenant'::uuid WHERE rejected_evidence = 'wrong tenant'
) scope;

INSERT INTO contract_finance.staff_indefinite_employment_verifications
    (tenant_id, branch_id, staff_id, workplace_id, org_unit_id, evidence_id,
     verified_at, valid_from, expires_on, revoked_at)
SELECT CASE WHEN c.rejected_evidence = 'wrong tenant' THEN :'other_tenant' ELSE :'tenant' END::uuid,
       CASE WHEN c.rejected_evidence = 'wrong branch' THEN :'other_branch' ELSE :'branch' END::uuid,
       :'staff',
       CASE WHEN c.rejected_evidence = 'wrong workplace' THEN verified.workplace_id ELSE c.workplace_id END,
       c.org_unit_id, gen_random_uuid(),
       transaction_timestamp() + CASE WHEN c.rejected_evidence = 'future verification' THEN interval '1 day' ELSE interval '-1 day' END,
       CASE WHEN c.rejected_evidence = 'not yet effective' THEN c.start_date
            WHEN c.rejected_evidence = 'started after order start' THEN :'legal_today'::date
            ELSE LEAST(c.start_date, :'legal_today'::date) - 1 END,
       CASE WHEN c.rejected_evidence = 'expired' THEN :'legal_today'::date
            WHEN c.rejected_evidence = 'expires on order end' THEN c.end_date
            ELSE GREATEST(c.end_date, :'legal_today'::date) + 1 END,
       CASE WHEN c.rejected_evidence = 'revoked' THEN transaction_timestamp() END
FROM dispatch_oracle_cases c
CROSS JOIN dispatch_oracle_cases verified
WHERE verified.case_id = :known_exception_id
  AND c.is_indefinite AND c.rejected_evidence IS DISTINCT FROM 'absent';

-- A classified employment contract and a dispatch document location are not verification.
WITH dispatch_contract AS (
    INSERT INTO contract_finance.individual_dispatch_contracts
        (tenant_id, workplace_id, org_unit_id, order_id, statutory_16_items_json, start_date, end_date,
         hourly_bill_rate_yen, overtime_bill_rate_yen, contract_status, signed_document_blob_uri)
    SELECT :'tenant', workplace_id, org_unit_id, order_id, '{}', start_date, end_date,
           2000, 2500, 'active', 'fixture://dispatch-document'
    FROM dispatch_oracle_cases WHERE rejected_evidence = 'absent'
    RETURNING tenant_id, contract_id
)
INSERT INTO contract_finance.employment_contracts
    (tenant_id, dispatch_contract_id, staff_id, employment_type, hourly_pay_rate_yen, overtime_pay_rate_yen,
     late_night_pay_rate_yen, holiday_pay_rate_yen, working_conditions_json)
SELECT tenant_id, contract_id, :'staff', 'indefinite_dispatch', 1163, 1454, 1454, 1571, '{}'
FROM dispatch_contract;
-- Inclusive terms stay within the ordinary (31+ days) dispatch path, including New Year's Day and leap day.
INSERT INTO matching_core.job_orders
    (tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title, work_station_cd, occupation_cd,
     min_pay_rate, max_pay_rate, bill_rate, start_date, end_date, contract_days, required_qual_codes, status,
     workplace_id, dispatch_permitted, minimum_shift_rest_hours, search_query_text)
SELECT :'tenant', order_id, :'branch', :'client', org_unit_id, 'TAP-DISPATCH-' || case_id, 'Fixture job',
       'ST-TOKYO', 'ISCO-4120', offered_wage, offered_wage, 2000, start_date,
       end_date, dispatch_end_day + 1, '{}', 'open', workplace_id, true, rest_hours, 'fixture'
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

-- These rows were loaded in this transaction, so autovacuum has no statistics for them.
ANALYZE dispatch_oracle_cases;
ANALYZE matching_core.job_orders;
ANALYZE matching_core.staff_profiles;
ANALYZE contract_finance.client_workplaces;
ANALYZE contract_finance.staff_org_unit_tenures;
ANALYZE contract_finance.staff_indefinite_employment_verifications;
ANALYZE industry_master.m_jis_prefectures;
ANALYZE industry_master.m_jis_municipalities;

CREATE ROLE staffmatch_pgtap_dispatch_oracle NOLOGIN NOSUPERUSER NOBYPASSRLS;
\set runtime_role staffmatch_pgtap_dispatch_oracle
\ir ../../grants/production_runtime.sql
GRANT SELECT ON dispatch_oracle_cases TO staffmatch_pgtap_dispatch_oracle;

SET LOCAL ROLE staffmatch_pgtap_dispatch_oracle;
SET LOCAL app.current_tenant_id = :'tenant';
SET LOCAL app.placement_generation = '1';
SET LOCAL app.current_stamp_id = 'shared';
SET LOCAL app.user_id = :'actor';
SET LOCAL app."current_role" = 'Operator';

SELECT ok(
    current_user = 'staffmatch_pgtap_dispatch_oracle'
    AND row_security_active('matching_core.job_orders')
    AND row_security_active('matching_core.staff_profiles')
    AND row_security_active('contract_finance.client_workplaces')
    AND row_security_active('contract_finance.staff_org_unit_tenures')
    AND row_security_active('contract_finance.staff_indefinite_employment_verifications'),
    'The dispatch differential runs under the restricted role with source-table RLS active'
);
SELECT throws_ok('SELECT evidence_id FROM contract_finance.staff_indefinite_employment_verifications',
                 '42501', NULL, 'Matching runtime cannot read the employment evidence reference');
SELECT throws_ok('UPDATE contract_finance.staff_indefinite_employment_verifications SET expires_on = expires_on WHERE false',
                 '42501', NULL, 'Matching runtime cannot change verification validity');
SELECT ok(NOT has_table_privilege('contract_finance.staff_indefinite_employment_verifications', 'INSERT, DELETE, TRUNCATE, TRIGGER')
          AND NOT has_any_column_privilege('contract_finance.staff_indefinite_employment_verifications', 'INSERT, UPDATE'),
          'Matching runtime cannot provision, revoke, or replace employment evidence');

WITH requested AS (
    SELECT array_agg(order_id ORDER BY case_id) AS order_ids
    FROM (
        SELECT order_id, case_id, (row_number() OVER (ORDER BY case_id) - 1) / 128 AS batch
        FROM dispatch_oracle_cases
    ) batched
    GROUP BY batch
), preflight AS MATERIALIZED (
    SELECT matching_core.verified_dispatch_order_ids(:'tenant', :'branch', order_ids) AS order_ids
    FROM requested
), pairs AS MATERIALIZED (
    SELECT e.order_id FROM preflight v
    CROSS JOIN LATERAL matching_core.eligible_candidate_pairs(:'tenant', :'branch', v.order_ids) e
    WHERE e.staff_id = :'staff'
), edges AS MATERIALIZED (
    SELECT e.order_id FROM requested r
    CROSS JOIN LATERAL matching_core.verified_dispatch_edges(:'tenant', :'branch', :'actor', r.order_ids) e
    WHERE e.staff_id = :'staff'
)
SELECT is(
    ARRAY[p.order_id IS NOT NULL, e.order_id IS NOT NULL],
    ARRAY[c.expected_feasible, c.expected_feasible],
    format('%s (case %s): end=%s (%s days), workplace cutoff=%s, individual cutoff=%s, wage=%s/%s, rest=%s h',
           COALESCE(c.rejected_evidence, CASE WHEN c.is_indefinite THEN 'Verified indefinite' ELSE 'Fixed term' END),
           c.case_id, c.end_date, c.dispatch_end_day + 1, c.office_conflict_date,
           c.individual_conflict_date, c.offered_wage, c.min_wage, c.rest_hours)
)
FROM dispatch_oracle_cases c
LEFT JOIN pairs p ON p.order_id = c.order_id
LEFT JOIN edges e ON e.order_id = c.order_id
ORDER BY c.case_id;

SELECT is((SELECT array_agg(DISTINCT branch_id ORDER BY branch_id)
           FROM contract_finance.staff_indefinite_employment_verifications),
          ARRAY[:'branch'::uuid, :'other_branch'::uuid],
          'The other-branch test has visible evidence that cannot authorize a different branch');
SELECT is((SELECT array_agg(DISTINCT tenant_id)
           FROM contract_finance.staff_indefinite_employment_verifications),
          ARRAY[:'tenant'::uuid], 'Matching runtime sees evidence only in its own tenant');
SET LOCAL app.user_id = :'single_branch_actor';
SELECT is((SELECT array_agg(DISTINCT branch_id)
           FROM contract_finance.staff_indefinite_employment_verifications),
          ARRAY[:'branch'::uuid], 'Matching runtime sees evidence only in assigned branches');
RESET app.user_id;
SELECT is_empty('SELECT tenant_id FROM contract_finance.staff_indefinite_employment_verifications',
                'Missing actor context fails closed on verification visibility');
SELECT is(
    EXISTS (
        SELECT 1 FROM matching_core.verified_dispatch_edges(:'tenant', :'branch', :'actor', ARRAY[c.order_id]) e
        WHERE e.staff_id = :'staff'
    ), false, 'An explicit operator argument cannot restore the exception without authenticated DB context'
) FROM dispatch_oracle_cases c WHERE c.case_id = :known_exception_id;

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
