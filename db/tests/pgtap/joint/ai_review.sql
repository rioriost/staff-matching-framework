\set ON_ERROR_STOP on
\setenv STAFFMATCH_JOINT_AI_REVIEW_FILE :ai_review_cases_file
\set oracle `jq -cse 'if length == 1 and .[0].schema_version == 1 and .[0].case_count == 512 then .[0].cases else error("expected one version-1 AI review oracle with 512 cases") end' -- "$STAFFMATCH_JOINT_AI_REVIEW_FILE"`
\setenv STAFFMATCH_JOINT_AI_REVIEW_FILE

BEGIN;
SELECT plan(1025);

CREATE TEMP TABLE ai_review_vectors (
    case_id INTEGER PRIMARY KEY, job_order BOOLEAN NOT NULL, current_source BOOLEAN NOT NULL,
    same_json BOOLEAN NOT NULL, same_embedding BOOLEAN NOT NULL, quarantined BOOLEAN NOT NULL,
    human_approval BOOLEAN NOT NULL, negative_discrimination_flag BOOLEAN NOT NULL,
    confidence_bp INTEGER NOT NULL CHECK (confidence_bp IN (8499, 8500, 10000, 10001)),
    expected_approved BOOLEAN NOT NULL,
    UNIQUE (job_order, current_source, same_json, same_embedding, quarantined, human_approval,
            negative_discrimination_flag, confidence_bp)
);
INSERT INTO ai_review_vectors SELECT *
FROM jsonb_populate_recordset(NULL::ai_review_vectors, :'oracle'::jsonb);
\unset oracle
SELECT is(count(*), 512::bigint, 'All distinct AI review vectors loaded') FROM ai_review_vectors;

CREATE FUNCTION pg_temp.run_ai_review(v ai_review_vectors)
RETURNS TABLE(accepted BOOLEAN, validated BOOLEAN, published BOOLEAN)
LANGUAGE plpgsql AS $$
DECLARE
    tenant CONSTANT uuid := '11111111-1111-1111-1111-111111111111';
    job CONSTANT uuid := 'cccccccc-0001-0001-0001-000000000001';
    staff CONSTANT uuid := 'aaaaaaaa-0001-0001-0001-000000000001';
    revision BIGINT;
    payload JSONB := jsonb_build_object('contains_discriminatory_terms', NOT v.negative_discrimination_flag);
    stage TEXT := CASE WHEN v.quarantined THEN 'quarantined' ELSE 'pending' END;
BEGIN
    IF v.job_order THEN
        SELECT o.revision INTO STRICT revision FROM matching_core.job_orders o
         WHERE o.tenant_id = tenant AND o.order_id = job;
        DELETE FROM matching_core.job_order_ai_staging WHERE tenant_id = tenant AND order_id = job;
        INSERT INTO matching_core.job_order_ai_staging
            (tenant_id, order_id, source_revision, extracted_json, embedding_vec, gate_status)
        VALUES (tenant, job, revision, payload, ARRAY[1.0], stage);
    ELSE
        SELECT s.revision INTO STRICT revision FROM matching_core.staff_profiles s
         WHERE s.tenant_id = tenant AND s.staff_id = staff;
        DELETE FROM matching_core.staff_ai_staging WHERE tenant_id = tenant AND staff_id = staff;
        INSERT INTO matching_core.staff_ai_staging
            (tenant_id, staff_id, source_revision, extracted_json, embedding_vec, gate_status)
        VALUES (tenant, staff, revision, payload, ARRAY[1.0], stage);
    END IF;

    BEGIN
        PERFORM matching_core.approve_ai_staging(
            CASE WHEN v.job_order THEN 'job_order' ELSE 'staff' END,
            tenant, CASE WHEN v.job_order THEN job ELSE staff END,
            CASE WHEN v.current_source THEN revision ELSE revision - 1 END,
            CASE WHEN v.same_json THEN payload ELSE payload || '{"different":true}'::jsonb END,
            ARRAY[CASE WHEN v.same_embedding THEN 1.0 ELSE 2.0 END],
            v.confidence_bp / 10000.0,
            CASE WHEN v.human_approval THEN 'human_approved' ELSE 'auto_approved' END
        );
        accepted := true;
    EXCEPTION WHEN invalid_parameter_value OR no_data_found THEN
        accepted := false;
    END;

    IF v.job_order THEN
        SELECT schema_valid AND validated_at IS NOT NULL INTO STRICT validated
        FROM matching_core.job_order_ai_staging WHERE tenant_id = tenant AND order_id = job;
        published := EXISTS (SELECT 1 FROM matching_core.v_published_job_order_ai
                              WHERE tenant_id = tenant AND order_id = job);
    ELSE
        SELECT schema_valid AND validated_at IS NOT NULL INTO STRICT validated
        FROM matching_core.staff_ai_staging WHERE tenant_id = tenant AND staff_id = staff;
        published := EXISTS (SELECT 1 FROM matching_core.v_published_staff_ai
                              WHERE tenant_id = tenant AND staff_id = staff);
    END IF;
    RETURN NEXT;
END;
$$;

CREATE TEMP TABLE ai_review_results AS
SELECT v.case_id, v.expected_approved, r.*
FROM ai_review_vectors v
CROSS JOIN LATERAL pg_temp.run_ai_review(v) r;

SELECT is(ARRAY[accepted, validated], ARRAY[expected_approved, expected_approved],
          format('AI review case %s records only an eligible review', case_id))
FROM ai_review_results ORDER BY case_id;
SELECT is(published, expected_approved, format('AI review case %s has the expected publication state', case_id))
FROM ai_review_results ORDER BY case_id;

SELECT * FROM finish();
ROLLBACK;
