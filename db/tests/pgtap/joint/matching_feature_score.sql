\set ON_ERROR_STOP on
\set tenant '11111111-1111-1111-1111-111111111111'
\set actor '00000000-0000-0000-0000-000000000086'
\set branch 'b0000000-0000-0000-0000-000000000086'
\set graph_branch 'b1000000-0000-0000-0000-000000000086'
\set client 'f0000000-0000-0000-0000-000000000086'
\set workplace 'c0000000-0000-0000-0000-000000000086'
\setenv STAFFMATCH_MATCHING_FEATURE_SCORE_FILE :matching_feature_score_file
\set oracle `jq -cse 'if length == 1 and .[0].schema_version == 2 and .[0].scale == 1000000000000000 then .[0].production else error("expected version-2 matching score oracle") end' -- "$STAFFMATCH_MATCHING_FEATURE_SCORE_FILE"`
\setenv STAFFMATCH_MATCHING_FEATURE_SCORE_FILE

BEGIN;
SELECT plan(73);

CREATE TEMP TABLE cosine_cases AS
SELECT * FROM jsonb_to_recordset(:'oracle'::jsonb -> 'cosines')
    AS c("case" text, a text, b text, expected bigint);
CREATE TEMP TABLE graph_cases AS
SELECT g.*, md5('tap-score-graph-staff/' || g."case")::uuid AS staff_id,
    md5('tap-score-graph-order/' || g."case")::uuid AS order_id
FROM jsonb_to_recordset(:'oracle'::jsonb -> 'graphs')
    AS g("case" text, required text[], held text[], expected bigint);
CREATE TEMP TABLE score_staff AS
SELECT s.staff_id AS id, s.embedding, s.hits, s.travel_minutes, s.walk_minutes, s.commute_cap,
    s.expected_commute_minutes, s.transfers, s.held,
    md5('tap-score-staff/' || s.staff_id)::uuid AS staff_id, 'ST-TAP-SCORE-' || s.staff_id AS station
FROM jsonb_to_recordset(:'oracle'::jsonb -> 'staff')
    AS s(staff_id integer, embedding double precision[], hits integer, travel_minutes smallint,
         walk_minutes smallint, commute_cap smallint, expected_commute_minutes smallint,
         transfers smallint, held text[]);
CREATE TEMP TABLE score_orders AS
SELECT o.order_id AS id, o.embedding, o.required, o.edges, o.top_k,
    md5('tap-score-order/' || o.order_id)::uuid AS order_id
FROM jsonb_to_recordset(:'oracle'::jsonb -> 'orders')
    AS o(order_id integer, embedding double precision[], required text[], edges jsonb, top_k jsonb);
\unset oracle

CREATE TEMP TABLE expected_edges AS
SELECT o.order_id, o.id AS order_case, s.staff_id, s.id AS staff_case, e.rrf, e.graph, e.features, e.utility_bp
FROM score_orders o
CROSS JOIN LATERAL jsonb_to_recordset(o.edges)
    AS e(staff_id integer, rrf bigint, graph bigint, features bigint[], utility_bp bigint)
JOIN score_staff s ON s.id = e.staff_id;
CREATE TEMP TABLE top_k_cases AS
SELECT o.order_id, o.id AS order_case, k.*
FROM score_orders o
CROSS JOIN LATERAL jsonb_to_recordset(o.top_k)
    AS k(k integer, size integer, allowed integer[], required integer[]);

SELECT ok(
    (SELECT count(DISTINCT "case") = 19 FROM cosine_cases) AND
    (SELECT count(DISTINCT "case") = 8 FROM graph_cases) AND
    (SELECT count(DISTINCT id) = 10 FROM score_staff) AND
    (SELECT count(DISTINCT (order_id, staff_id)) = 11 FROM expected_edges) AND
    (SELECT count(DISTINCT (order_id, k)) = 10 FROM top_k_cases),
    'Complete distinct Lean cosine, graph, commute, edge, and top-k cases loaded');

SELECT is(count(*), 3::bigint, 'All three nonnegative route constraints validate existing rows')
FROM pg_constraint
WHERE contype = 'c' AND convalidated AND (
    (conrelid = 'industry_master.m_station_travel_matrix'::regclass
        AND conname IN ('station_travel_minutes_nonnegative', 'station_transfer_count_nonnegative'))
    OR (conrelid = 'matching_core.staff_profiles'::regclass AND conname = 'staff_station_walk_minutes_nonnegative')
);

INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids)
VALUES (:'tenant', :'actor', :'actor', 'tenant_operator', ARRAY[:'branch'::uuid, :'graph_branch'::uuid]);
INSERT INTO contract_finance.client_workplaces
    (tenant_id, workplace_id, client_company_id, workplace_name, municipality_cd, office_conflict_date)
VALUES (:'tenant', :'workplace', :'client', 'Scoring fixture', '13101', DATE '2031-01-01');
INSERT INTO industry_master.m_rail_stations
    (station_cd, station_name, line_name, operator_name, municipality_cd, station_lat, station_lon)
SELECT station, station, 'Fixture line', 'Fixture operator', '13101', 0, 0 FROM score_staff;
INSERT INTO industry_master.m_station_travel_matrix
    (from_station_cd, to_station_cd, travel_minutes, transfer_count, estimated_monthly_pass)
SELECT station, 'ST-TOKYO', travel_minutes, transfers, 0 FROM score_staff;

INSERT INTO matching_core.staff_profiles
    (tenant_id, staff_id, branch_id, display_code, masked_name, nearest_station_cd, station_walk_minutes,
     max_commute_minutes, desired_min_wage, available_from, verified_qual_codes, resume_search_text)
SELECT :'tenant', staff_id, :'branch', 'TAP-SCORE-' || id, 'Masked fixture', station,
    walk_minutes, commute_cap, 1500,
    DATE '2028-04-01', held, repeat('rust ', hits)
FROM score_staff
UNION ALL
SELECT :'tenant'::uuid, staff_id, :'graph_branch'::uuid, 'TAP-SCORE-' || "case", 'Masked fixture',
    'ST-SHINJUKU', 0, 120, 1500, DATE '2028-04-01', held, '' FROM graph_cases;

INSERT INTO matching_core.job_orders
    (tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title, work_station_cd, occupation_cd,
     min_pay_rate, max_pay_rate, bill_rate, start_date, end_date, contract_days, workplace_id,
     dispatch_permitted, minimum_shift_rest_hours, required_qual_codes, search_query_text)
SELECT :'tenant', order_id, :'branch', :'client', :'branch', 'TAP-SCORE-' || id, 'Scoring fixture',
    'ST-TOKYO', 'ISCO-2512', 1500, 1700, 2000, DATE '2028-04-01', DATE '2028-05-01', 31, :'workplace',
    true, 11, required, 'rust'
FROM score_orders
UNION ALL
SELECT :'tenant'::uuid, order_id, :'graph_branch'::uuid, :'client'::uuid, :'graph_branch'::uuid,
    'TAP-SCORE-' || "case", 'Graph fixture', 'ST-TOKYO', 'ISCO-2512', 1500, 1700, 2000,
    DATE '2028-04-01', DATE '2028-05-01', 31, :'workplace'::uuid, true, 11, required, '' FROM graph_cases;

INSERT INTO matching_core.job_order_ai_staging
    (tenant_id, order_id, source_revision, extracted_json, embedding_vec, schema_valid, confidence_score, gate_status)
SELECT :'tenant', order_id, 1, '{"contains_discriminatory_terms":false}', embedding, true, 0.95, 'auto_approved'
FROM score_orders;
INSERT INTO matching_core.staff_ai_staging
    (tenant_id, staff_id, source_revision, extracted_json, embedding_vec, schema_valid, confidence_score, gate_status)
SELECT :'tenant', staff_id, 1, '{}', embedding, true, 0.95, 'auto_approved'
FROM score_staff WHERE embedding IS NOT NULL;

SELECT throws_ok(
    $$UPDATE industry_master.m_station_travel_matrix SET travel_minutes = -1
      WHERE from_station_cd = 'ST-TAP-SCORE-0' AND to_station_cd = 'ST-TOKYO'$$,
    '23514', 'new row for relation "m_station_travel_matrix" violates check constraint "station_travel_minutes_nonnegative"',
    'Negative station travel times are rejected by the schema');
SELECT throws_ok(
    $$UPDATE industry_master.m_station_travel_matrix SET transfer_count = -1
      WHERE from_station_cd = 'ST-TAP-SCORE-0' AND to_station_cd = 'ST-TOKYO'$$,
    '23514', 'new row for relation "m_station_travel_matrix" violates check constraint "station_transfer_count_nonnegative"',
    'Negative transfer counts are rejected by the schema');
SELECT throws_ok(
    $$UPDATE matching_core.staff_profiles SET station_walk_minutes = -1 WHERE display_code = 'TAP-SCORE-0'$$,
    '23514', 'new row for relation "staff_profiles" violates check constraint "staff_station_walk_minutes_nonnegative"',
    'Negative station walk times are rejected by the schema');

CREATE ROLE staffmatch_pgtap_feature_score NOLOGIN NOSUPERUSER NOBYPASSRLS;
\set runtime_role staffmatch_pgtap_feature_score
\ir ../../../grants/production_runtime.sql
GRANT SELECT ON cosine_cases, graph_cases, score_staff, score_orders, expected_edges, top_k_cases
    TO staffmatch_pgtap_feature_score;
SET LOCAL ROLE staffmatch_pgtap_feature_score;
SET LOCAL app.current_tenant_id = :'tenant';
SET LOCAL app.placement_generation = '1';
SET LOCAL app.current_stamp_id = 'shared';
SET LOCAL app.user_id = :'actor';
SET LOCAL app."current_role" = 'Operator';
SELECT ok(current_user = 'staffmatch_pgtap_feature_score'
    AND row_security_active('matching_core.staff_profiles')
    AND row_security_active('matching_core.job_orders'),
    'Comparison exercises actual scoring functions under restricted production grants');

SELECT ok(abs(matching_core.cosine_similarity_vec(a::double precision[], b::double precision[])
              - expected / 1e15::float8) < 2e-12, 'Production cosine: ' || "case")
FROM cosine_cases ORDER BY "case";
SELECT ok(abs(matching_core.eval_age_graph_compatibility(:'tenant', staff_id, order_id)
              - expected / 1e15::float8) < 2e-12, 'Production graph: ' || "case")
FROM graph_cases ORDER BY "case";
SELECT ok(COALESCE(abs(a.graph_skill_compat_score - g.expected / 1e15::float8) < 2e-12, false),
          'Prepared pair graph score: ' || g."case")
FROM graph_cases g
LEFT JOIN LATERAL matching_core.score_dispatch_candidates(
    :'tenant', NULL, NULL, 1,
    ARRAY[ROW(g.order_id, g.staff_id, 0, 0)::matching_core.dispatch_pair]
) a ON true
ORDER BY g."case";

SELECT is((
    SELECT e.commute_minutes
    FROM matching_core.eligible_candidate_pairs(
        :'tenant', :'branch', ARRAY[(SELECT order_id FROM score_orders WHERE id = 0)]) e
    WHERE e.staff_id = s.staff_id AND e.commute_minutes >= 0
), s.expected_commute_minutes,
    format('Commute threshold: travel %s plus walk %s with cap %s',
        s.travel_minutes, s.walk_minutes, s.commute_cap))
FROM score_staff s ORDER BY s.id;

CREATE TEMP TABLE actual_edges AS
SELECT * FROM matching_core.fetch_eligible_candidate_edges(
    :'tenant', :'branch', :'actor', (SELECT array_agg(order_id) FROM score_orders), 100);
CREATE TEMP TABLE actual_utilities AS
SELECT * FROM matching_core.verified_dispatch_edges(
    :'tenant', :'branch', :'actor', (SELECT array_agg(order_id) FROM score_orders));

SELECT is(
    (SELECT jsonb_agg(ROW(order_id, staff_id) ORDER BY order_id, staff_id) FROM actual_edges),
    (SELECT jsonb_agg(ROW(order_id, staff_id) ORDER BY order_id, staff_id) FROM expected_edges),
    'Production scoring returns exactly the expected candidate pairs across order partitions');

SELECT ok(COALESCE(
    cardinality(a.published_feature_vec) = 5 AND
    a.published_feature_vec[4] BETWEEN 0.0 AND 1.0 AND
    a.published_feature_vec[5] BETWEEN 0.0 AND 1.0 AND
    abs(a.hybrid_rrf_score - e.rrf / 1e15::float8) < 2e-12 AND
    abs(a.graph_skill_compat_score - e.graph / 1e15::float8) < 2e-12 AND
    NOT EXISTS (
        SELECT FROM unnest(a.published_feature_vec, e.features) WITH ORDINALITY f(actual, expected, axis)
        WHERE actual IS NULL OR expected IS NULL OR
            NOT abs(actual - expected / 1e15::float8) < CASE WHEN axis = 2 THEN 2e-8 ELSE 2e-12 END
    ) AND u.score_bp = e.utility_bp, false),
    format('Production feature vector, fused rank and allocation utility: order %s staff %s',
        e.order_case, e.staff_case))
FROM expected_edges e
LEFT JOIN actual_edges a USING (order_id, staff_id)
LEFT JOIN actual_utilities u USING (order_id, staff_id)
ORDER BY e.order_case, e.staff_case;

SELECT ok(
    cardinality(a.ids) = t.size AND a.ids <@ t.allowed AND a.ids @> t.required,
    format('Production top-k preserves rank and allows boundary ties: order %s k=%s', t.order_case, t.k))
FROM top_k_cases t
CROSS JOIN LATERAL (
    SELECT COALESCE(array_agg(s.id), ARRAY[]::integer[]) AS ids
    FROM matching_core.fetch_eligible_candidate_edges(:'tenant', :'branch', :'actor', ARRAY[t.order_id], t.k) e
    JOIN score_staff s USING (staff_id)
) a
ORDER BY t.order_case, t.k;

RESET ROLE;
SELECT * FROM finish();
ROLLBACK;
