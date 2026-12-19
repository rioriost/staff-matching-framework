\set ON_ERROR_STOP on
\setenv STAFFMATCH_JOINT_FEEDBACK_BATCH_FILE :joint_feedback_batch_file
\set oracle `jq -cse 'if length == 1 and .[0].schema_version == 1 and .[0].case_count == 6480 then .[0].cases else error("expected one version-1 batch oracle with 6480 cases") end' -- "$STAFFMATCH_JOINT_FEEDBACK_BATCH_FILE"`
\setenv STAFFMATCH_JOINT_FEEDBACK_BATCH_FILE

BEGIN;
SELECT plan(6485);

CREATE TEMP TABLE feedback_batch_vectors (
    case_id INTEGER PRIMARY KEY,
    axis INTEGER NOT NULL, verdict TEXT NOT NULL, step_bp BIGINT NOT NULL,
    weights_bp INTEGER[] NOT NULL, features_bp INTEGER[] NOT NULL, signals TEXT[] NOT NULL,
    proposed_weights_bp INTEGER[] NOT NULL, applied_weights_bp INTEGER[] NOT NULL,
    previous_score_bp_ratio INTEGER[] NOT NULL, proposed_score_bp_ratio INTEGER[] NOT NULL,
    applied_score_bp_ratio INTEGER[] NOT NULL, score_direction TEXT NOT NULL,
    score_changed_in_verdict_direction BOOLEAN NOT NULL,
    weight_update_blocked_by_score_direction BOOLEAN NOT NULL,
    UNIQUE (axis, verdict, step_bp, weights_bp, features_bp, signals)
);
INSERT INTO feedback_batch_vectors SELECT *
FROM jsonb_populate_recordset(NULL::feedback_batch_vectors, :'oracle'::jsonb);
\unset oracle
SELECT is(count(*), 6480::bigint, 'All distinct batch feedback vectors loaded') FROM feedback_batch_vectors;

CREATE ROLE staffmatch_pgtap_feedback_batch NOLOGIN NOSUPERUSER NOBYPASSRLS;
\set runtime_role staffmatch_pgtap_feedback_batch
\ir ../../../grants/production_runtime.sql
SET LOCAL ROLE staffmatch_pgtap_feedback_batch;
SELECT throws_ok(
    $$SELECT * FROM matching_core.evaluate_feedback_batch(
        '{1500,1500,1500,1500,1500}', '{9000,1500,8000,2000,7000}', 0, 'ACCEPT', 180,
        '{none,positive,concern,none,none}')$$,
    '42501', NULL, 'The production grants do not enable the batch calculation');
RESET ROLE;

GRANT SELECT ON feedback_batch_vectors TO staffmatch_pgtap_feedback_batch;
GRANT EXECUTE ON FUNCTION matching_core.evaluate_feedback_batch(INTEGER[], INTEGER[], INTEGER, TEXT, BIGINT, TEXT[])
    TO staffmatch_pgtap_feedback_batch;
SET LOCAL ROLE staffmatch_pgtap_feedback_batch;

SELECT is(
    ROW(a.proposed_weights_bp, a.applied_weights_bp, a.previous_score_bp_ratio, a.proposed_score_bp_ratio,
        a.applied_score_bp_ratio, a.score_direction, a.score_changed_in_verdict_direction,
        a.weight_update_blocked_by_score_direction)::text,
    ROW(v.proposed_weights_bp, v.applied_weights_bp, v.previous_score_bp_ratio, v.proposed_score_bp_ratio,
        v.applied_score_bp_ratio, v.score_direction, v.score_changed_in_verdict_direction,
        v.weight_update_blocked_by_score_direction)::text,
    format('Normalized feedback batch %s (%s axis %s, step %s)', v.case_id, v.verdict, v.axis, v.step_bp))
FROM feedback_batch_vectors v
LEFT JOIN LATERAL matching_core.evaluate_feedback_batch(
    v.weights_bp, v.features_bp, v.axis, v.verdict, v.step_bp, v.signals) a ON true
ORDER BY v.case_id;

SELECT throws_ok(format($sql$
    SELECT * FROM matching_core.evaluate_feedback_batch(
        '{1500,1500,1500,1500,1500}', '{9000,1500,8000,2000,7000}', 0, 'ACCEPT', 180, %L)
    $sql$, signals), '22023', NULL, description)
FROM (VALUES
    ('{positive,concern}', 'Reject signal vectors of the wrong length'),
    ('{none,NULL,concern,none,none}', 'Reject null signals'),
    ('{none,positive,unexpected,none,none}', 'Reject unknown signals')
) invalid(signals, description);

SELECT * FROM finish();
ROLLBACK;
