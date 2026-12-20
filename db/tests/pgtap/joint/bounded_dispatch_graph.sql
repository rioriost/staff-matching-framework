\set ON_ERROR_STOP on
\set tenant '11111111-1111-1111-1111-111111111111'
\set other_tenant '22222222-2222-2222-2222-222222222222'
\set actor '00000000-0000-0000-0000-000000000086'
\set client 'f0000000-0000-0000-0000-000000000086'
\set workplace 'f0000000-0000-0000-0000-000000000087'
\setenv STAFFMATCH_BOUNDED_DISPATCH_FILE :bounded_dispatch_file
\set oracle `jq -cse 'if length == 1 and (.[0] | type == "array" and length == 9) then .[0] else error("expected nine bounded dispatch cases") end' -- "$STAFFMATCH_BOUNDED_DISPATCH_FILE"`
\setenv STAFFMATCH_BOUNDED_DISPATCH_FILE

BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT plan(17);

CREATE TEMP TABLE bounded_dispatch_vectors (
    case_id text PRIMARY KEY,
    requested_groups text[] NOT NULL,
    expected_eligible_count bigint NOT NULL,
    expected_rows bigint NOT NULL,
    expected_has_edges boolean NOT NULL
);
INSERT INTO bounded_dispatch_vectors
SELECT * FROM jsonb_populate_recordset(NULL::bounded_dispatch_vectors, :'oracle'::jsonb);
\unset oracle

-- A, B and C each contribute 100 × 125 general edges. B also has an
-- extra order with one eligible worker and an unverified order with 125 matches.
CREATE TEMP TABLE bounded_dispatch_branches AS
SELECT label, md5('tap-bounded-dispatch/branch/' || label)::uuid AS branch_id
FROM (VALUES ('a'), ('b'), ('c')) AS fixture(label);

CREATE TEMP TABLE bounded_dispatch_orders AS
SELECT b.label, b.branch_id, n, md5('tap-bounded-dispatch/order/' || b.label || '/' || n)::uuid AS order_id,
       CASE n WHEN 101 THEN ARRAY['extra'] WHEN 102 THEN ARRAY['unverified']
              ELSE ARRAY[b.label, b.label || n] END AS request_labels
FROM bounded_dispatch_branches b
CROSS JOIN LATERAL generate_series(1, CASE WHEN b.label = 'b' THEN 102 ELSE 100 END) AS g(n);

CREATE TEMP TABLE bounded_dispatch_cases AS
SELECT v.*, ARRAY(
    SELECT o.order_id
    FROM unnest(v.requested_groups) WITH ORDINALITY AS req(label, position)
    JOIN (
        SELECT order_id, request_labels, n FROM bounded_dispatch_orders
        UNION ALL
        SELECT md5('tap-bounded-dispatch/unknown')::uuid, ARRAY['unknown'], 1
    ) o ON req.label = ANY(o.request_labels)
    ORDER BY req.position, o.n
) AS order_ids
FROM bounded_dispatch_vectors v;

INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids)
SELECT :'tenant', :'actor', :'actor', 'tenant_operator', array_agg(branch_id) FROM bounded_dispatch_branches;

INSERT INTO contract_finance.client_workplaces
    (tenant_id, workplace_id, client_company_id, workplace_name, municipality_cd, office_conflict_date)
VALUES (:'tenant', :'workplace', :'client', 'Bounded dispatch fixture', '13101', '2030-01-01');

INSERT INTO matching_core.job_orders
    (tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title,
     work_station_cd, occupation_cd, min_pay_rate, max_pay_rate, bill_rate,
     start_date, end_date, contract_days, required_qual_codes, search_query_text,
     workplace_id, dispatch_permitted, minimum_shift_rest_hours)
SELECT :'tenant', order_id, branch_id, :'client', branch_id, 'TAP-BOUND-' || label || n,
       'Bounded dispatch fixture', 'ST-TOKYO', 'ISCO-2512', 1500, 1700, 2000,
       DATE '2028-04-01', DATE '2028-05-01', 31,
       CASE WHEN n = 101 THEN ARRAY['TAP-BOUND-EXTRA', 'TAP-BOUND-GENERAL', 'TAP-BOUND-EXTRA']
            ELSE ARRAY['TAP-BOUND-GENERAL'] END,
       CASE n WHEN 1 THEN 'boundedalpha' WHEN 2 THEN 'boundedbeta' ELSE 'boundedneutral' END,
       :'workplace', n <> 102, 11
FROM bounded_dispatch_orders;

INSERT INTO matching_core.staff_profiles
    (tenant_id, staff_id, branch_id, display_code, masked_name, nearest_station_cd,
     desired_min_wage, available_from, verified_qual_codes, resume_search_text)
SELECT :'tenant', md5('tap-bounded-dispatch/staff/' || b.label || '/' || n)::uuid,
       b.branch_id, 'TAP-BOUND-' || b.label || n, 'Masked fixture', 'ST-SHINJUKU', 1500,
       DATE '2028-04-01', CASE WHEN n = 126 THEN ARRAY[]::text[]
           WHEN b.label = 'b' AND n = 1 THEN '[0:3]={TAP-BOUND-GENERAL,TAP-BOUND-EXTRA,TAP-BOUND-EXTRA,NULL}'::text[]
           WHEN n = 1 THEN ARRAY['TAP-BOUND-GENERAL', 'TAP-BOUND-EXTRA']
           ELSE ARRAY['TAP-BOUND-GENERAL'] END,
       CASE n WHEN 1 THEN 'boundedalpha' WHEN 2 THEN 'boundedbeta' ELSE 'boundedneutral' END
FROM bounded_dispatch_branches b
CROSS JOIN LATERAL generate_series(1, CASE WHEN b.label = 'b' THEN 126 ELSE 125 END) AS g(n);

-- Give lexical and published-vector rankings different leaders in both orders.
INSERT INTO matching_core.job_order_ai_staging
    (tenant_id, order_id, source_revision, extracted_json, embedding_vec, schema_valid, confidence_score, gate_status)
SELECT tenant_id, order_id, revision, '{"contains_discriminatory_terms":false}',
       CASE job_code WHEN 'TAP-BOUND-a1' THEN ARRAY[1.0, 0.0] ELSE ARRAY[0.0, 1.0] END::float8[],
       true, 0.95, 'auto_approved'
FROM matching_core.job_orders
WHERE tenant_id = :'tenant' AND job_code IN ('TAP-BOUND-a1', 'TAP-BOUND-a2');

INSERT INTO matching_core.staff_ai_staging
    (tenant_id, staff_id, source_revision, extracted_json, embedding_vec, schema_valid, confidence_score, gate_status)
SELECT tenant_id, staff_id, revision, '{}',
       CASE display_code WHEN 'TAP-BOUND-a1' THEN ARRAY[0.0, 1.0] ELSE ARRAY[1.0, 0.0] END::float8[],
       true, 0.95, 'auto_approved'
FROM matching_core.staff_profiles
WHERE tenant_id = :'tenant' AND display_code IN ('TAP-BOUND-a1', 'TAP-BOUND-a2');

SELECT is(count(*), 2::bigint, 'Bounded dispatch and its branch eligibility query use caller privileges')
FROM pg_proc
WHERE oid IN ('matching_core.bounded_dispatch_edges(uuid,uuid[])'::regprocedure,
    'matching_core.dispatch_eligible_branch_pairs(uuid,uuid)'::regprocedure)
  AND NOT prosecdef;

CREATE ROLE staffmatch_pgtap_dispatch_graph NOLOGIN NOSUPERUSER NOBYPASSRLS;
\set runtime_role staffmatch_pgtap_dispatch_graph
\ir ../../../grants/production_runtime.sql
GRANT SELECT ON bounded_dispatch_cases, bounded_dispatch_orders TO staffmatch_pgtap_dispatch_graph;

SET LOCAL ROLE staffmatch_pgtap_dispatch_graph;
SET LOCAL app.current_tenant_id = :'tenant';
SET LOCAL app.placement_generation = '1';
SET LOCAL app.current_stamp_id = 'shared';
SET LOCAL app.user_id = :'actor';
SET LOCAL app."current_role" = 'Operator';
SELECT ok(current_user = 'staffmatch_pgtap_dispatch_graph'
    AND row_security_active('matching_core.job_orders')
    AND row_security_active('matching_core.staff_profiles')
    AND row_security_active('contract_finance.client_workplaces'),
    'Both edge queries run with production grants under FORCE RLS');

-- Score each reference order separately to bypass the multi-order qualification shortlist.
CREATE TEMP TABLE bounded_dispatch_expected_edges AS
WITH requested AS MATERIALIZED (
    SELECT c.case_id, c.expected_eligible_count, o.branch_id, o.order_id
    FROM bounded_dispatch_cases c
    JOIN bounded_dispatch_orders o ON o.order_id = ANY(c.order_ids)
    WHERE c.expected_has_edges
)
SELECT r.case_id, r.expected_eligible_count AS eligible_count, e.*
FROM requested r
CROSS JOIN LATERAL matching_core.verified_dispatch_edges(:'tenant', r.branch_id, :'actor', ARRAY[r.order_id]) e;

CREATE TEMP TABLE bounded_dispatch_observed_edges AS
SELECT c.case_id, e.*
FROM bounded_dispatch_cases c
CROSS JOIN LATERAL matching_core.bounded_dispatch_edges(:'tenant', c.order_ids) e
WHERE c.expected_has_edges;

SELECT is((SELECT count(*) FROM bounded_dispatch_expected_edges e WHERE e.case_id = c.case_id),
          c.expected_rows, c.case_id || ': reference population matches Lean')
FROM bounded_dispatch_cases c WHERE c.expected_has_edges ORDER BY c.case_id;
SELECT ok(count(DISTINCT score_bp) > 1, 'Reference exercises non-uniform published-vector and lexical ranks')
FROM bounded_dispatch_expected_edges WHERE case_id = 'single_order';
SELECT bag_eq(
    format('SELECT eligible_count, order_id, staff_id, score_bp FROM bounded_dispatch_observed_edges WHERE case_id = %L',
           c.case_id),
    format('SELECT eligible_count, order_id, staff_id, score_bp FROM bounded_dispatch_expected_edges WHERE case_id = %L',
           c.case_id),
    c.case_id || ': complete identity and score bag (including repeated count)'
)
FROM bounded_dispatch_cases c WHERE c.expected_has_edges ORDER BY c.case_id;

RESET ROLE;
-- A positive control must reach this tripwire; empty and saturated envelopes must not.
CREATE OR REPLACE FUNCTION matching_core.eval_age_graph_compatibility(
    p_req_quals text[], p_staff_quals text[]
) RETURNS double precision LANGUAGE plpgsql STABLE AS $$
BEGIN
    RAISE EXCEPTION 'bounded dispatch reached graph scoring';
END;
$$;
SET LOCAL ROLE staffmatch_pgtap_dispatch_graph;

SELECT throws_ok(
    format('SELECT * FROM matching_core.bounded_dispatch_edges(%L, %L)', :'tenant', c.order_ids),
    'P0001', 'bounded dispatch reached graph scoring', 'Admitted dispatch reaches the actual scoring path'
)
FROM bounded_dispatch_cases c WHERE c.case_id = 'single_order';

SELECT results_eq(
    format('SELECT * FROM matching_core.bounded_dispatch_edges(%L, %L)', :'tenant', c.order_ids),
    format('SELECT %s::bigint, NULL::uuid, NULL::uuid, NULL::bigint FROM generate_series(1, %s)',
           c.expected_eligible_count, c.expected_rows),
    c.case_id || ': count-only envelope, no scoring'
)
FROM bounded_dispatch_cases c WHERE NOT c.expected_has_edges AND c.case_id <> 'hidden_by_tenant_rls'
ORDER BY c.case_id;

SET LOCAL app.current_tenant_id = :'other_tenant';
SELECT results_eq(
    format('SELECT * FROM matching_core.bounded_dispatch_edges(%L, %L)', :'tenant', c.order_ids),
    format('SELECT %s::bigint, NULL::uuid, NULL::uuid, NULL::bigint FROM generate_series(1, %s)',
           c.expected_eligible_count, c.expected_rows),
    'A real admitted order is hidden when the caller is outside its tenant'
)
FROM bounded_dispatch_cases c WHERE c.case_id = 'hidden_by_tenant_rls';

RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
