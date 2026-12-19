\set ON_ERROR_STOP on
\set legacy_oracle `jq -ce '.normalized_learning_vectors | map(.case_id |= ("legacy/" + tostring) | .score_direction = .expected_score_direction)' contracts/lean-oracle-vectors.json`
\if :{?joint_feedback_cases_file}
\setenv STAFFMATCH_JOINT_FEEDBACK_CASES_FILE :joint_feedback_cases_file
\set boundary_oracle `jq -cse 'if length == 1 and .[0].schema_version == 1 and (.[0].cases | length) == 10000 then .[0].cases | to_entries | map(select(.value.domain == "normalized_feedback") | .value.input + .value.expected + {case_id: ("boundary/" + (.key | tostring))}) else error("expected one version-1 boundary oracle with 10000 cases") end' -- "$STAFFMATCH_JOINT_FEEDBACK_CASES_FILE"`
\setenv STAFFMATCH_JOINT_FEEDBACK_CASES_FILE
\set boundary_count 7979
\else
\set boundary_count 0
\endif

BEGIN;
SELECT plan(12 + :boundary_count + 12);

CREATE TEMP TABLE feedback_oracle_vectors (
    case_id TEXT PRIMARY KEY,
    axis INTEGER NOT NULL, verdict TEXT NOT NULL, step_bp BIGINT NOT NULL,
    weights_bp INTEGER[] NOT NULL, features_bp INTEGER[] NOT NULL,
    updated_weights_bp INTEGER[] NOT NULL,
    previous_score_bp_ratio INTEGER[] NOT NULL, updated_score_bp_ratio INTEGER[] NOT NULL,
    score_direction TEXT NOT NULL,
    UNIQUE (axis, verdict, step_bp, weights_bp, features_bp)
);
INSERT INTO feedback_oracle_vectors
SELECT * FROM jsonb_populate_recordset(NULL::feedback_oracle_vectors, :'legacy_oracle'::jsonb);
\unset legacy_oracle
\if :{?joint_feedback_cases_file}
INSERT INTO feedback_oracle_vectors
SELECT * FROM jsonb_populate_recordset(NULL::feedback_oracle_vectors, :'boundary_oracle'::jsonb);
\unset boundary_oracle
\endif
SELECT is(count(*), (12 + :boundary_count)::bigint, 'All distinct normalized feedback vectors loaded')
FROM feedback_oracle_vectors;

CREATE ROLE staffmatch_pgtap_feedback_oracle NOLOGIN NOSUPERUSER NOBYPASSRLS;
\set runtime_role staffmatch_pgtap_feedback_oracle
\ir ../../grants/production_runtime.sql
SET LOCAL ROLE staffmatch_pgtap_feedback_oracle;
SELECT throws_ok(
    $$SELECT * FROM matching_core.evaluate_single_axis_feedback('{1500,1500,1500,1500,1500}', '{9000,0,0,0,0}', 0, 'ACCEPT', 180)$$,
    '42501', NULL, 'The production grants do not enable the calculation');
RESET ROLE;

GRANT SELECT ON feedback_oracle_vectors TO staffmatch_pgtap_feedback_oracle;
GRANT EXECUTE ON FUNCTION matching_core.evaluate_single_axis_feedback(INTEGER[], INTEGER[], INTEGER, TEXT, BIGINT),
    matching_core.evaluate_feedback_batch(INTEGER[], INTEGER[], INTEGER, TEXT, BIGINT, TEXT[])
    TO staffmatch_pgtap_feedback_oracle;
SET LOCAL ROLE staffmatch_pgtap_feedback_oracle;

SELECT is(
    ROW(a.proposed_weights_bp, a.applied_weights_bp, a.previous_score_bp_ratio, a.proposed_score_bp_ratio,
        a.applied_score_bp_ratio, a.score_direction, a.score_changed_in_verdict_direction,
        a.weight_update_blocked_by_score_direction)::text,
    ROW(v.updated_weights_bp, CASE WHEN g.moved THEN v.updated_weights_bp ELSE v.weights_bp END,
        v.previous_score_bp_ratio, v.updated_score_bp_ratio,
        CASE WHEN g.moved THEN v.updated_score_bp_ratio ELSE v.previous_score_bp_ratio END,
        v.score_direction, g.moved, NOT g.moved AND v.weights_bp <> v.updated_weights_bp)::text,
    format('Normalized feedback %s (%s axis %s, step %s)', v.case_id, v.verdict, v.axis, v.step_bp))
FROM feedback_oracle_vectors v
CROSS JOIN LATERAL (
    SELECT v.updated_score_bp_ratio[1]::bigint * v.previous_score_bp_ratio[2]
        - v.previous_score_bp_ratio[1]::bigint * v.updated_score_bp_ratio[2] AS cross_delta
) d
CROSS JOIN LATERAL (
    SELECT (CASE WHEN v.verdict = 'ACCEPT' THEN d.cross_delta ELSE -d.cross_delta END) * 100000000.0
        > v.previous_score_bp_ratio[2] * v.updated_score_bp_ratio[2] AS moved
) g
LEFT JOIN LATERAL matching_core.evaluate_single_axis_feedback(
    v.weights_bp, v.features_bp, v.axis, v.verdict, v.step_bp) a ON true
ORDER BY v.case_id;

-- A one-point cross delta gives a real increase; changing the weight sum puts it on either side of 1e-12.
SELECT ok(score_direction = 'higher' AND weight_update_blocked_by_score_direction
    AND applied_weights_bp = ARRAY[1500, 2500, 2499, 2500, 2500],
    'An exact increase below the scoring tolerance does not apply')
FROM matching_core.evaluate_single_axis_feedback(
    '{1500,2500,2499,2500,2500}', '{5000,4999,5001,5000,5000}', 0, 'ACCEPT', 1);
SELECT ok(score_direction = 'higher' AND score_changed_in_verdict_direction
    AND applied_weights_bp = ARRAY[1501, 1875, 1874, 1875, 1875],
    'An exact increase above the scoring tolerance applies')
FROM matching_core.evaluate_single_axis_feedback(
    '{1500,1875,1874,1875,1875}', '{5000,4999,5001,5000,5000}', 0, 'ACCEPT', 1);

SELECT throws_ok(
    $$SELECT * FROM matching_core.evaluate_single_axis_feedback(NULL, '{9000,0,0,0,0}', 0, 'ACCEPT', 180)$$,
    '22023', NULL, 'Reject null weights');
SELECT throws_ok(format('SELECT * FROM matching_core.evaluate_single_axis_feedback(%L, %L, %L, %L, %L)',
    COALESCE(weights, '{1500,1500,1500,1500,1500}'), COALESCE(features, '{9000,0,0,0,0}'),
    COALESCE(axis, 0), COALESCE(verdict, 'ACCEPT'), COALESCE(step, 180)),
    '22023', NULL, description)
FROM (VALUES
    ('[0:4]={1500,1500,1500,1500,1500}', NULL, NULL, NULL, NULL, 'Reject zero-based SQL arrays'),
    ('{499,1500,1500,1500,1500}', NULL, NULL, NULL, NULL, 'Reject out-of-range weights'),
    (NULL, '{10001,0,0,0,0}', NULL, NULL, NULL, 'Reject out-of-range features'),
    (NULL, '{NULL,0,0,0,0}', NULL, NULL, NULL, 'Reject null feature elements'),
    (NULL, NULL, 5, NULL, NULL, 'Reject unknown axes'),
    (NULL, NULL, NULL, 'UNKNOWN', NULL, 'Reject unknown verdicts'),
    (NULL, NULL, NULL, NULL, 4294967296, 'Reject steps above the u32 maximum')
) invalid(weights, features, axis, verdict, step, description);

SELECT * FROM finish();
ROLLBACK;
