\set ON_ERROR_STOP on
\setenv STAFFMATCH_SNAPSHOT_CASES_FILE :snapshot_cases_file
\set oracle `jq -cse 'if length == 1 and (.[0] | length) == 11 then .[0] else error("expected one candidate snapshot oracle with 11 cases") end' -- "$STAFFMATCH_SNAPSHOT_CASES_FILE"`
\setenv STAFFMATCH_SNAPSHOT_CASES_FILE

SELECT plan(20);
SELECT throws_ok(
    'SELECT matching_core.capture_candidate_score_snapshot(NULL, NULL, NULL, NULL, NULL, NULL, NULL)',
    '55000', 'Candidate capture requires a stable database snapshot',
    'Capture cannot mix reads from a READ COMMITTED transaction');

BEGIN ISOLATION LEVEL REPEATABLE READ;
\set tenant '11111111-1111-1111-1111-111111111111'
\set job 'cccccccc-0001-0001-0001-000000000001'
\set staff 'aaaaaaaa-0001-0001-0001-000000000001'
\set branch 'b0000000-0000-0000-0000-000000000001'
\set large_branch 'f7000000-0000-0000-0000-000000000011'
\set actor 'f7000000-0000-0000-0000-000000000001'
SET LOCAL app.current_tenant_id TO :'tenant';

UPDATE matching_core.job_orders SET start_date = '2026-10-10',
    workplace_id = 'f0000000-0000-0000-0000-000000000101', dispatch_permitted = true, minimum_shift_rest_hours = 11
WHERE tenant_id = :'tenant' AND order_id = :'job';

INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids)
SELECT :'tenant', actor, actor, 'tenant_operator', branches
FROM (VALUES
    (:'actor'::uuid, ARRAY[:'branch'::uuid, :'large_branch'::uuid]),
    ('f7000000-0000-0000-0000-000000000002'::uuid, ARRAY[:'branch'::uuid]),
    ('f7000000-0000-0000-0000-000000000003'::uuid, '{}'::uuid[])
) AS fixtures(actor, branches);

INSERT INTO matching_core.job_orders (tenant_id, order_id, branch_id, client_id, org_unit_id, job_code,
    title, work_station_cd, occupation_cd, min_pay_rate, max_pay_rate, bill_rate,
    start_date, end_date, contract_days, required_qual_codes, search_query_text, workplace_id,
    dispatch_permitted, minimum_shift_rest_hours)
SELECT o.tenant_id, f.order_id, f.branch, o.client_id, o.org_unit_id, 'SNAPSHOT-' || f.order_id,
    'Snapshot fixture', o.work_station_cd, o.occupation_cd, o.min_pay_rate, o.max_pay_rate, o.bill_rate,
    o.start_date, o.end_date, o.contract_days, o.required_qual_codes, o.search_query_text, o.workplace_id,
    f.permitted, o.minimum_shift_rest_hours
FROM matching_core.job_orders o CROSS JOIN (VALUES
    ('f7000000-0000-0000-0000-000000000012'::uuid, :'branch'::uuid, false),
    ('f7000000-0000-0000-0000-000000000013'::uuid, :'large_branch'::uuid, true)
) f(order_id, branch, permitted)
WHERE o.tenant_id = :'tenant' AND o.order_id = :'job';

INSERT INTO matching_core.staff_profiles (tenant_id, staff_id, branch_id, display_code, masked_name,
    nearest_station_cd, station_walk_minutes, max_commute_minutes, desired_min_wage, available_from, verified_qual_codes)
SELECT tenant_id, md5('snapshot-over-cap-' || n)::uuid, :'large_branch', 'SNAPSHOT-' || n, 'Masked fixture',
    nearest_station_cd, station_walk_minutes, max_commute_minutes, desired_min_wage, available_from, verified_qual_codes
FROM matching_core.staff_profiles CROSS JOIN generate_series(1, 25001) AS fixtures(n)
WHERE tenant_id = :'tenant' AND staff_id = :'staff';

CREATE TEMP TABLE snapshot_cases (id text PRIMARY KEY, expected boolean);
INSERT INTO snapshot_cases SELECT * FROM jsonb_populate_recordset(NULL::snapshot_cases, :'oracle'::jsonb);
\unset oracle
SELECT is(count(*), 11::bigint, 'All distinct Lean snapshot cases loaded') FROM snapshot_cases;

CREATE FUNCTION pg_temp.run_capture(case_id text)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    tenant CONSTANT uuid := '11111111-1111-1111-1111-111111111111';
    job uuid := 'cccccccc-0001-0001-0001-000000000001';
    staff uuid := 'aaaaaaaa-0001-0001-0001-000000000001';
    actor uuid := 'f7000000-0000-0000-0000-000000000001';
    snapshot uuid := md5('capture:' || case_id)::uuid;
    generation bigint := 1;
    stamp text := 'shared';
    existed boolean;
BEGIN
    IF case_id IN ('first', 'replay', 'wrong_actor', 'wrong_pair') THEN
        snapshot := md5('capture:first')::uuid;
    END IF;
    CASE case_id
        WHEN 'wrong_actor' THEN actor := 'f7000000-0000-0000-0000-000000000002';
        WHEN 'unassigned' THEN actor := 'f7000000-0000-0000-0000-000000000003';
        WHEN 'stale' THEN generation := 2;
        WHEN 'stamp' THEN stamp := 'f7000000-0000-0000-0000-000000000001';
        WHEN 'tenant' THEN PERFORM set_config('app.current_tenant_id', '', true);
        WHEN 'prohibited' THEN job := 'f7000000-0000-0000-0000-000000000012';
        WHEN 'oversized' THEN
            job := 'f7000000-0000-0000-0000-000000000013';
            staff := md5('snapshot-over-cap-1')::uuid;
        WHEN 'wrong_pair', 'unqualified' THEN staff := 'aaaaaaaa-0001-0001-0001-000000000002';
        WHEN 'first', 'fresh', 'replay' THEN NULL;
        ELSE RAISE EXCEPTION 'Unexpected snapshot oracle case: %', case_id;
    END CASE;
    SELECT EXISTS (
        SELECT FROM matching_core.candidate_score_snapshots WHERE tenant_id = tenant AND snapshot_id = snapshot
    ) INTO existed;
    PERFORM matching_core.capture_candidate_score_snapshot(tenant, snapshot, job, staff, actor, generation, stamp);
    IF NOT EXISTS (
        SELECT FROM matching_core.candidate_score_snapshots WHERE tenant_id = tenant AND snapshot_id = snapshot
    ) THEN
        RAISE EXCEPTION 'Snapshot capture returned without a persisted row';
    END IF;
    RETURN NOT existed;
EXCEPTION WHEN object_not_in_prerequisite_state THEN
    RETURN NULL;
END;
$$;

SELECT is(pg_temp.run_capture('first'), true, 'The first authorized capture inserts a row');
CREATE TEMP TABLE frozen_snapshot AS
SELECT * FROM matching_core.candidate_score_snapshots
WHERE tenant_id = :'tenant' AND snapshot_id = md5('capture:first')::uuid;
SELECT is(pg_temp.run_capture(id), expected, 'Lean capture case: ' || id) FROM snapshot_cases ORDER BY id;
SELECT is(
    (SELECT to_jsonb(s) FROM matching_core.candidate_score_snapshots s
        WHERE tenant_id = :'tenant' AND snapshot_id = md5('capture:first')::uuid),
    (SELECT to_jsonb(s) FROM frozen_snapshot s),
    'Retry preserves the exact timestamp, version, inputs and score');
SELECT ok(EXISTS (
    SELECT FROM frozen_snapshot s
    JOIN matching_core.job_orders o USING (tenant_id, order_id)
    JOIN matching_core.staff_profiles p USING (tenant_id, staff_id)
    JOIN matching_core.verified_dispatch_edges(:'tenant', :'branch', :'actor', ARRAY[:'job'::uuid]) e USING (order_id, staff_id)
    JOIN matching_core.fetch_eligible_candidate_edges(:'tenant', :'branch', :'actor', ARRAY[:'job'::uuid], 1) f USING (order_id, staff_id)
    WHERE s.order_revision = o.revision AND s.staff_revision = p.revision AND s.score_bp = e.score_bp
      AND s.observations = f.published_feature_vec AND s.hybrid_rrf_score = f.hybrid_rrf_score
      AND s.model_version = 'dispatch-rrf-graph-v1'
), 'Stored observations and revisions are the actual production scoring inputs');

CREATE ROLE staffmatch_pgtap_capture_runtime NOLOGIN NOSUPERUSER NOBYPASSRLS;
\set runtime_role staffmatch_pgtap_capture_runtime
\ir ../../../grants/production_runtime.sql
SELECT ok(NOT has_table_privilege(:'runtime_role', 'matching_core.candidate_score_snapshots', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
    AND NOT has_function_privilege(:'runtime_role',
        'matching_core.capture_candidate_score_snapshot(uuid,uuid,uuid,uuid,uuid,bigint,text)', 'EXECUTE'),
    'Ordinary BFF runtime cannot read, write or create snapshots');

SELECT throws_ok(
    'UPDATE matching_core.candidate_score_snapshots SET score_bp = 0',
    '23514', 'A candidate scoring snapshot cannot be rewritten', 'Even privileged application SQL cannot rewrite evidence');
SELECT throws_ok(
    'TRUNCATE matching_core.candidate_score_snapshots, matching_core.candidate_evaluations',
    '23514', 'A candidate scoring snapshot cannot be rewritten', 'No truncate is allowed');
SELECT ok(EXISTS (
    SELECT FROM saas_control.stamp_copy_relations()
    WHERE namespace = 'matching_core' AND relation = 'candidate_score_snapshots'
), 'Candidate evidence participates in the Stamp copy manifest');

SELECT * FROM finish();
ROLLBACK;
