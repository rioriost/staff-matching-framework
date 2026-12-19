\set ON_ERROR_STOP on
\setenv STAFFMATCH_PUBLICATION_HISTORY_FILE :publication_history_file
\set oracle `jq -cse 'if length == 1 and (.[0] | type == "array" and length == 10) then .[0] else error("expected 10 publication histories") end' -- "$STAFFMATCH_PUBLICATION_HISTORY_FILE"`
\setenv STAFFMATCH_PUBLICATION_HISTORY_FILE

BEGIN;
SELECT plan(74);

CREATE TEMP TABLE publication_histories (
    case_id INTEGER PRIMARY KEY, job_order BOOLEAN NOT NULL, steps JSONB NOT NULL
);
INSERT INTO publication_histories
SELECT * FROM jsonb_populate_recordset(NULL::publication_histories, :'oracle'::jsonb);
\unset oracle
SELECT is(count(*), 10::bigint, 'All publication history cases loaded') FROM publication_histories;
SELECT is(sum(jsonb_array_length(steps)), 72::bigint, 'All history steps loaded') FROM publication_histories;

CREATE FUNCTION pg_temp.run_history(v publication_histories)
RETURNS TABLE (step_index INTEGER, actual JSONB, expected JSONB)
LANGUAGE plpgsql AS $$
DECLARE
    tenant CONSTANT uuid := '11111111-1111-1111-1111-111111111111';
    source_id CONSTANT uuid := CASE WHEN v.job_order THEN 'cccccccc-0001-0001-0001-000000000001'
                                   ELSE 'aaaaaaaa-0001-0001-0001-000000000001' END;
    source_table CONSTANT text := CASE WHEN v.job_order THEN 'job_orders' ELSE 'staff_profiles' END;
    staging_table CONSTANT text := CASE WHEN v.job_order THEN 'job_order_ai_staging' ELSE 'staff_ai_staging' END;
    published_view CONSTANT text := CASE WHEN v.job_order THEN 'v_published_job_order_ai' ELSE 'v_published_staff_ai' END;
    source_key CONSTANT text := CASE WHEN v.job_order THEN 'order_id' ELSE 'staff_id' END;
    edit_column CONSTANT text := CASE WHEN v.job_order THEN 'title' ELSE 'masked_name' END;
    payload CONSTANT jsonb := '{"contains_discriminatory_terms":false}';
    initial_revision bigint;
    current_revision bigint;
    target_revision bigint;
    visible_revision bigint;
    reviewed_embedding float8[];
    step jsonb;
    accepted boolean;
    affected bigint;
BEGIN
    EXECUTE format('SELECT revision FROM matching_core.%I WHERE tenant_id = $1 AND %I = $2', source_table, source_key)
        INTO STRICT initial_revision USING tenant, source_id;
    EXECUTE format('DELETE FROM matching_core.%I WHERE tenant_id = $1 AND %I = $2', staging_table, source_key)
        USING tenant, source_id;
    step_index := 0;
    FOR step IN SELECT value FROM jsonb_array_elements(v.steps) LOOP
        step_index := step_index + 1;
        target_revision := initial_revision + (step->>'target')::bigint - 1;
        accepted := true;
        BEGIN
            CASE step->>'action'
            WHEN 'stage' THEN
                EXECUTE format(
                    'INSERT INTO matching_core.%I
                     (tenant_id, %I, source_revision, extracted_json, embedding_vec) VALUES ($1, $2, $3, $4, ARRAY[1.0])',
                    staging_table, source_key)
                    USING tenant, source_id, target_revision, payload;
            WHEN 'approve' THEN
                EXECUTE format(
                    'SELECT embedding_vec FROM matching_core.%I WHERE tenant_id = $1 AND %I = $2 AND source_revision = $3',
                    staging_table, source_key)
                    INTO reviewed_embedding USING tenant, source_id, target_revision;
                PERFORM matching_core.approve_ai_staging(
                    CASE WHEN v.job_order THEN 'job_order' ELSE 'staff' END,
                    tenant, source_id, target_revision, payload,
                    COALESCE(reviewed_embedding, ARRAY[1.0]::float8[]), 0.90, 'auto_approved');
            WHEN 'edit_payload' THEN
                EXECUTE format(
                    'UPDATE matching_core.%I SET embedding_vec = ARRAY[embedding_vec[1] + 1]
                      WHERE tenant_id = $1 AND %I = $2 AND source_revision = $3', staging_table, source_key)
                    USING tenant, source_id, target_revision;
                GET DIAGNOSTICS affected = ROW_COUNT;
                accepted := affected = 1;
            WHEN 'edit_source' THEN
                EXECUTE format(
                    'UPDATE matching_core.%I SET %I = %I || %L WHERE tenant_id = $1 AND %I = $2',
                    source_table, edit_column, edit_column, ' revised', source_key)
                    USING tenant, source_id;
            WHEN 'rollback_revision' THEN
                EXECUTE format('UPDATE matching_core.%I SET revision = $3 WHERE tenant_id = $1 AND %I = $2',
                    source_table, source_key)
                    USING tenant, source_id, target_revision;
            ELSE
                RAISE EXCEPTION 'Unknown publication action: %', step->>'action';
            END CASE;
        EXCEPTION WHEN check_violation OR unique_violation OR no_data_found THEN
            accepted := false;
        END;
        EXECUTE format('SELECT revision FROM matching_core.%I WHERE tenant_id = $1 AND %I = $2', source_table, source_key)
            INTO STRICT current_revision USING tenant, source_id;
        EXECUTE format('SELECT (SELECT source_revision FROM matching_core.%I WHERE tenant_id = $1 AND %I = $2)',
            published_view, source_key)
            INTO STRICT visible_revision USING tenant, source_id;
        actual := jsonb_build_object('accepted', accepted, 'revision', current_revision - initial_revision + 1,
            'visible', visible_revision - initial_revision + 1);
        expected := step - 'action' - 'target';
        RETURN NEXT;
    END LOOP;
END;
$$;

CREATE TEMP TABLE publication_results AS
SELECT h.case_id, h.job_order, r.*
FROM (SELECT * FROM publication_histories ORDER BY case_id) h
CROSS JOIN LATERAL pg_temp.run_history(h) r;

SELECT is(actual, expected, format('History %s (%s) step %s: admitted, source revision and visibility',
    case_id, CASE WHEN job_order THEN 'job' ELSE 'staff' END, step_index))
FROM publication_results ORDER BY case_id, step_index;
SELECT * FROM finish();
ROLLBACK;
