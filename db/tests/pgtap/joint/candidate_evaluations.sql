\set ON_ERROR_STOP on
\setenv STAFFMATCH_EVALUATION_CASES_FILE :evaluation_cases_file
\set oracle `jq -cse 'if length == 1 and (.[0] | type == "array" and length == 39) then .[0] else error("expected one candidate evaluation oracle with 39 cases") end' -- "$STAFFMATCH_EVALUATION_CASES_FILE"`
\setenv STAFFMATCH_EVALUATION_CASES_FILE

SELECT plan(52);
CREATE TEMP TABLE evaluation_cases (
    id text PRIMARY KEY, verdict text, reason_code text, expected text NOT NULL
);
INSERT INTO evaluation_cases
SELECT * FROM jsonb_populate_recordset(NULL::evaluation_cases, :'oracle'::jsonb);
\unset oracle
SELECT is(count(*), 39::bigint, 'All distinct Lean evaluation cases loaded') FROM evaluation_cases;

BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT throws_ok(
    format('SELECT matching_core.record_candidate_evaluation(NULL, NULL, NULL, NULL, NULL, %L, %L)',
        verdict, reason_code),
    expected, NULL, 'Lean evaluation case: ' || id)
FROM evaluation_cases WHERE id = 'read_committed';
COMMIT;

BEGIN ISOLATION LEVEL REPEATABLE READ;
\set tenant '11111111-1111-1111-1111-111111111111'
\set job 'cccccccc-0001-0001-0001-000000000001'
\set staff 'aaaaaaaa-0001-0001-0001-000000000001'
\set branch 'b0000000-0000-0000-0000-000000000001'
\set other_branch 'fa000000-0000-0000-0000-000000000011'
\set actor 'fa000000-0000-0000-0000-000000000001'
\set manager 'fa000000-0000-0000-0000-000000000002'
\set inactive 'fa000000-0000-0000-0000-000000000003'
\set unassigned 'fa000000-0000-0000-0000-000000000004'
\set record_proc 'matching_core.record_candidate_evaluation(uuid,uuid,uuid,bigint,text,text,text)'
SET LOCAL app.current_tenant_id TO :'tenant';
SET LOCAL TimeZone TO 'UTC';

CREATE ROLE staffmatch_pgtap_evaluation_base NOLOGIN NOSUPERUSER NOBYPASSRLS;
CREATE ROLE staffmatch_pgtap_evaluation_runtime LOGIN NOSUPERUSER NOBYPASSRLS;
\set runtime_role staffmatch_pgtap_evaluation_base
\ir ../../../grants/production_runtime.sql
\set runtime_role staffmatch_pgtap_evaluation_runtime
\ir ../../../grants/production_runtime.sql
\ir ../../../grants/production_evaluations.sql
SET LOCAL ROLE staffmatch_pgtap_evaluation_base;
SELECT throws_ok(
    'SELECT matching_core.record_candidate_evaluation(NULL, NULL, NULL, 1, ''shared'', ''ACCEPT'', ''SKILL_FIT'')',
    '42501', NULL, 'Ordinary BFF runtime cannot call the evaluation entry point');
RESET ROLE;
SELECT ok(p.prosecdef AND NOT EXISTS (
    SELECT FROM aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) WHERE grantee = 0
), 'Evaluation uses a private SECURITY DEFINER entry point')
FROM pg_proc p WHERE oid = :'record_proc'::regprocedure;
SELECT ok(
    has_function_privilege(:'runtime_role', :'record_proc', 'EXECUTE')
    AND NOT has_function_privilege(:'runtime_role',
        'matching_core.capture_candidate_score_snapshot(uuid,uuid,uuid,uuid,uuid,bigint,text)', 'EXECUTE')
    AND NOT EXISTS (
        SELECT FROM (VALUES ('staffmatch_pgtap_evaluation_base'), (:'runtime_role')) AS roles(role_name)
        CROSS JOIN (VALUES ('matching_core.candidate_evaluations'), ('matching_core.candidate_score_snapshots')) AS r(rel)
        WHERE has_table_privilege(roles.role_name, r.rel, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
           OR has_any_column_privilege(roles.role_name, r.rel, 'SELECT,INSERT,UPDATE,REFERENCES')
    ),
    'Opt-in grants execution without enabling private capture or direct table access');

INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids, is_active)
SELECT :'tenant', actor, actor, role, branches, active
FROM (VALUES
    (:'actor'::uuid, 'tenant_operator', ARRAY[:'branch'::uuid, :'other_branch'::uuid], true),
    (:'manager'::uuid, 'tenant_branch_manager', ARRAY[:'branch'::uuid, :'other_branch'::uuid], true),
    (:'inactive'::uuid, 'tenant_operator', ARRAY[:'branch'::uuid], false),
    (:'unassigned'::uuid, 'tenant_operator', ARRAY[:'other_branch'::uuid], true)
) AS fixtures(actor, role, branches, active);

INSERT INTO matching_core.job_orders (tenant_id, order_id, branch_id, client_id, org_unit_id, job_code,
    title, work_station_cd, occupation_cd, min_pay_rate, max_pay_rate, bill_rate,
    start_date, end_date, contract_days)
SELECT o.tenant_id, md5('evaluation-order:' || f.id)::uuid, o.branch_id, o.client_id, o.org_unit_id,
    'EVALUATION-' || f.id, o.title, o.work_station_cd, o.occupation_cd, o.min_pay_rate, o.max_pay_rate,
    o.bill_rate, o.start_date, o.end_date, o.contract_days
FROM matching_core.job_orders o CROSS JOIN (VALUES ('order_moved'), ('historical_evidence')) f(id)
WHERE o.tenant_id = :'tenant' AND o.order_id = :'job';

INSERT INTO matching_core.staff_profiles (tenant_id, staff_id, branch_id, display_code, masked_name,
    nearest_station_cd, station_walk_minutes, max_commute_minutes, desired_min_wage, available_from)
SELECT p.tenant_id, md5('evaluation-staff:' || f.id)::uuid, p.branch_id, 'EVALUATION-' || f.id,
    p.masked_name, p.nearest_station_cd, p.station_walk_minutes, p.max_commute_minutes,
    p.desired_min_wage, p.available_from
FROM matching_core.staff_profiles p CROSS JOIN (VALUES ('staff_moved'), ('historical_evidence')) f(id)
WHERE p.tenant_id = :'tenant' AND p.staff_id = :'staff';

-- The capture suite proves how evidence is created; here it is pre-existing input.
WITH snapshots AS (
    SELECT id FROM evaluation_cases WHERE id NOT IN (
        'read_committed', 'missing_snapshot', 'replay', 'conflict_reason', 'conflict_verdict', 'invalid_retry',
        'stale_generation', 'wrong_stamp', 'tenant_mismatch', 'actor_mismatch', 'non_matching_claim',
        'membership_role_mismatch', 'wrong_owner'
    )
    UNION ALL SELECT 'prior'
)
INSERT INTO matching_core.candidate_score_snapshots (tenant_id, snapshot_id, branch_id, order_id,
    order_revision, staff_id, staff_revision, operator_id, model_version, score_bp, observations, hybrid_rrf_score)
SELECT o.tenant_id, md5('candidate-evaluation:' || s.id)::uuid, o.branch_id, o.order_id, o.revision,
    p.staff_id, p.revision, CASE s.id WHEN 'branch_manager' THEN :'manager'::uuid
        WHEN 'inactive_member' THEN :'inactive'::uuid WHEN 'unassigned_branch' THEN :'unassigned'::uuid
        ELSE :'actor'::uuid END,
    'dispatch-rrf-graph-v1', 5000, ARRAY[0.5, 12, 0.5, 0.5, 0.5]::double precision[], 0.5
FROM snapshots s
JOIN matching_core.job_orders o ON o.tenant_id = :'tenant'
    AND o.order_id = CASE WHEN s.id IN ('order_moved', 'historical_evidence')
        THEN md5('evaluation-order:' || s.id)::uuid ELSE :'job'::uuid END
JOIN matching_core.staff_profiles p ON p.tenant_id = o.tenant_id AND p.branch_id = o.branch_id
    AND p.staff_id = CASE WHEN s.id IN ('staff_moved', 'historical_evidence')
        THEN md5('evaluation-staff:' || s.id)::uuid ELSE :'staff'::uuid END;

CREATE TEMP TABLE original_snapshots AS TABLE matching_core.candidate_score_snapshots;
CREATE TEMP TABLE original_weights AS TABLE public.operator_weight_profiles;
CREATE TEMP TABLE original_demo_feedback AS TABLE public.matching_evaluations;
CREATE TEMP TABLE original_evaluation_count AS SELECT count(*) AS total FROM matching_core.candidate_evaluations;

CREATE FUNCTION pg_temp.run_candidate_evaluation(case_id text, requested_verdict text, requested_reason text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    tenant CONSTANT uuid := '11111111-1111-1111-1111-111111111111';
    manager CONSTANT uuid := 'fa000000-0000-0000-0000-000000000002';
    actor uuid := 'fa000000-0000-0000-0000-000000000001';
    snapshot uuid := md5('candidate-evaluation:' || case_id)::uuid;
    signed_tenant uuid := tenant;
    signed_actor uuid;
    signed_role text := 'Operator';
    generation bigint := 1;
    stamp text := 'shared';
    original jsonb;
    persisted jsonb;
    response jsonb;
    error_state text;
BEGIN
    IF case_id IN ('replay', 'conflict_reason', 'conflict_verdict', 'invalid_retry', 'stale_generation',
        'wrong_stamp', 'tenant_mismatch', 'actor_mismatch', 'non_matching_claim', 'membership_role_mismatch',
        'wrong_owner') THEN
        snapshot := md5('candidate-evaluation:prior')::uuid;
    END IF;
    CASE case_id
        WHEN 'branch_manager', 'wrong_owner' THEN actor := manager; signed_role := 'BranchManager';
        WHEN 'inactive_member' THEN actor := 'fa000000-0000-0000-0000-000000000003';
        WHEN 'unassigned_branch' THEN actor := 'fa000000-0000-0000-0000-000000000004';
        WHEN 'non_matching_claim' THEN signed_role := 'Viewer';
        WHEN 'membership_role_mismatch' THEN signed_role := 'BranchManager';
        WHEN 'stale_generation' THEN generation := 2;
        WHEN 'wrong_stamp' THEN stamp := 'fa000000-0000-0000-0000-000000000001';
        WHEN 'tenant_mismatch' THEN signed_tenant := '22222222-2222-2222-2222-222222222222';
        ELSE NULL;
    END CASE;
    signed_actor := CASE WHEN case_id = 'actor_mismatch' THEN manager ELSE actor END;

    SELECT to_jsonb(e) INTO original FROM matching_core.candidate_evaluations e
    WHERE e.tenant_id = tenant AND e.snapshot_id = snapshot;
    IF case_id = 'inactive_tenant' THEN
        UPDATE saas_control.tenants SET status = 'suspended' WHERE tenant_id = tenant;
    END IF;
    IF case_id = 'replay' THEN
        PERFORM set_config('TimeZone', 'Asia/Tokyo', true);
    END IF;
    BEGIN
        PERFORM set_config('app.current_tenant_id', signed_tenant::text, true);
        PERFORM set_config('app.user_id', signed_actor::text, true);
        PERFORM set_config('app.current_role', signed_role, true);
        PERFORM set_config('app.placement_generation', generation::text, true);
        PERFORM set_config('app.current_stamp_id', stamp, true);
        SET LOCAL ROLE staffmatch_pgtap_evaluation_runtime;
        response := matching_core.record_candidate_evaluation(
            tenant, snapshot, actor, generation, stamp, requested_verdict, requested_reason);
    EXCEPTION WHEN OTHERS THEN
        error_state := SQLSTATE;
    END;
    RESET ROLE;
    PERFORM set_config('app.current_tenant_id', tenant::text, true);
    PERFORM set_config('TimeZone', 'UTC', true);
    IF case_id = 'inactive_tenant' THEN
        UPDATE saas_control.tenants SET status = 'active' WHERE tenant_id = tenant;
    END IF;

    SELECT to_jsonb(e) INTO persisted FROM matching_core.candidate_evaluations e
    WHERE e.tenant_id = tenant AND e.snapshot_id = snapshot;
    IF error_state IS NOT NULL THEN
        IF persisted IS DISTINCT FROM original THEN
            RAISE EXCEPTION 'Denied evaluation changed persisted data for %', case_id;
        END IF;
        RETURN error_state;
    END IF;
    IF persisted IS NULL OR response IS DISTINCT FROM (persisted - 'tenant_id')
       OR (persisted->>'verdict') IS DISTINCT FROM requested_verdict
       OR (persisted->>'reason_code') IS DISTINCT FROM requested_reason
       OR (persisted->>'recorded_at') IS NULL THEN
        RAISE EXCEPTION 'Evaluation response and persisted decision differ for %', case_id;
    END IF;
    IF original IS NOT NULL THEN
        IF persisted IS DISTINCT FROM original THEN
            RAISE EXCEPTION 'Evaluation retry changed the stored response for %', case_id;
        END IF;
        RETURN 'replayed';
    END IF;
    RETURN 'inserted';
END;
$$;

SELECT is(pg_temp.run_candidate_evaluation(id, 'ACCEPT', 'SKILL_FIT'), 'inserted',
    'An authorized initial call inserts and returns decision ' || id)
FROM (VALUES ('prior'), ('order_moved'), ('staff_moved')) AS fixtures(id);

UPDATE matching_core.job_orders SET branch_id = :'other_branch'
WHERE tenant_id = :'tenant' AND order_id = md5('evaluation-order:order_moved')::uuid;
UPDATE matching_core.staff_profiles SET branch_id = :'other_branch'
WHERE tenant_id = :'tenant' AND staff_id = md5('evaluation-staff:staff_moved')::uuid;
UPDATE matching_core.job_orders SET status = 'closed'
WHERE tenant_id = :'tenant' AND order_id = md5('evaluation-order:historical_evidence')::uuid;
UPDATE matching_core.staff_profiles SET availability_status = 'placed'
WHERE tenant_id = :'tenant' AND staff_id = md5('evaluation-staff:historical_evidence')::uuid;

SELECT is(pg_temp.run_candidate_evaluation(id, verdict, reason_code), expected, 'Lean evaluation case: ' || id)
FROM evaluation_cases WHERE id <> 'read_committed' ORDER BY id;
SELECT is(count(*), (SELECT total FROM original_evaluation_count) + 3
    + (SELECT count(*) FROM evaluation_cases WHERE expected = 'inserted'),
    'Only first decisions add evaluation rows') FROM matching_core.candidate_evaluations;
SELECT results_eq(
    'SELECT * FROM matching_core.candidate_score_snapshots ORDER BY tenant_id, snapshot_id',
    'SELECT * FROM original_snapshots ORDER BY tenant_id, snapshot_id',
    'Recording decisions does not update candidate scoring evidence');
SELECT results_eq(
    'SELECT * FROM public.operator_weight_profiles ORDER BY tenant_id, operator_id',
    'SELECT * FROM original_weights ORDER BY tenant_id, operator_id',
    'Recording decisions leaves all demo learning weights unchanged');
SELECT results_eq(
    'SELECT * FROM public.matching_evaluations ORDER BY evaluation_id',
    'SELECT * FROM original_demo_feedback ORDER BY evaluation_id',
    'Production decisions do not enter the demo feedback history');
SELECT throws_ok(
    format('UPDATE matching_core.candidate_evaluations SET verdict = ''REJECT'' WHERE tenant_id = %L
            AND snapshot_id = md5(''candidate-evaluation:prior'')::uuid', :'tenant'),
    '23514', NULL, 'Privileged fixture SQL cannot rewrite a recorded decision');
SELECT throws_ok(
    'TRUNCATE matching_core.candidate_evaluations',
    '23514', NULL, 'No truncate can erase recorded decisions');

SELECT * FROM finish();
ROLLBACK;
