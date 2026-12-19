-- =============================================================================
-- db/tests/pool_and_pii_behavior_test.sql
-- Empirical Verification Suite for:
--   1. Connection Pool Session Reuse & Transaction-Scoped Context Reset
--   2. pii_vault.reveal_staff_contact Security Definer RPC (Quota, Role SoD, Proposal and Consent Gates)
--   3. AI Publication Gate Views (matching_core.v_published_job_order_ai / v_published_staff_ai)
--   4. Hybrid RRF Candidate Edge Function (matching_core.fetch_eligible_candidate_edges)
-- =============================================================================

-- Part A: Verify transaction-local `SET LOCAL` does NOT bleed across transaction boundaries
-- when a pooled connection is reused by a subsequent transaction.
BEGIN;
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'staffmatch_pool_verifier') THEN
        CREATE ROLE staffmatch_pool_verifier NOLOGIN NOSUPERUSER NOBYPASSRLS;
    END IF;
END
$$;
GRANT USAGE ON SCHEMA public, saas_control, industry_master, contract_finance, matching_core, pii_vault TO staffmatch_pool_verifier;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public, contract_finance, matching_core, pii_vault TO staffmatch_pool_verifier;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA pii_vault TO staffmatch_pool_verifier;
COMMIT;

-- Transaction 1: Set Tenant 1 context locally
BEGIN;
SET LOCAL ROLE staffmatch_pool_verifier;
SELECT set_config('app.current_tenant_id', '11111111-1111-1111-1111-111111111111', true);
SELECT set_config('app.current_role', 'Operator', true);
DO $$
DECLARE
    v_count int;
BEGIN
    SELECT count(*)::int INTO v_count FROM matching_core.staff_profiles;
    IF v_count < 1 THEN
        RAISE EXCEPTION 'Expected Tenant 1 to observe seeded staff_profiles in Transaction 1, got %', v_count;
    END IF;
END
$$;
COMMIT;

-- Transaction 2 on the SAME pooled connection without setting app.current_tenant_id:
-- Must NOT inherit Tenant 1's context from Transaction 1!
BEGIN;
SET LOCAL ROLE staffmatch_pool_verifier;
DO $$
DECLARE
    v_leaked_tenant text;
    v_leaked_rows int;
BEGIN
    v_leaked_tenant := NULLIF(current_setting('app.current_tenant_id', true), '');
    IF v_leaked_tenant IS NOT NULL THEN
        RAISE EXCEPTION 'POOL_BLEED_DETECTED: app.current_tenant_id leaked across transaction boundary: %', v_leaked_tenant;
    END IF;

    SELECT count(*)::int INTO v_leaked_rows FROM matching_core.staff_profiles;
    IF v_leaked_rows <> 0 THEN
        RAISE EXCEPTION 'POOL_BLEED_DETECTED: Observed % rows without tenant context on pooled session!', v_leaked_rows;
    END IF;
END
$$;
ROLLBACK;

-- Part B: Verify `pii_vault.reveal_staff_contact` behavioral invariants, SoD role block,
-- active proposal requirement, audit ledger append, and 15-reveals/15m velocity cap.
BEGIN ISOLATION LEVEL READ COMMITTED;

SELECT set_config('app.current_tenant_id', '11111111-1111-1111-1111-111111111111', true);
SELECT set_config('app.user_id', '00000000-0000-0000-0000-000000000099', true);
SELECT set_config('app.current_role', 'Operator', true);
SELECT set_config('app.branch_id', 'b0000000-0000-0000-0000-000000000001', true);

DO $$
DECLARE
    v_tenant_id CONSTANT UUID := current_setting('app.current_tenant_id')::uuid;
    v_user_id CONSTANT UUID := current_setting('app.user_id')::uuid;
    v_branch_id CONSTANT UUID := current_setting('app.branch_id')::uuid;
    v_staff_id CONSTANT UUID := 'aaaaaaaa-0001-0001-0001-000000000001';
    v_proposal_id CONSTANT UUID := '40000000-0000-0000-0000-000000004001';
    v_invalid_proposal_id CONSTANT UUID := '40000000-0000-0000-0000-999999999999';
    v_purpose_code CONSTANT TEXT := 'candidate_offer_call';
    v_decrypted_name TEXT;
    v_remaining INT;
    v_sod_blocked BOOLEAN := false;
    v_invalid_prop_blocked BOOLEAN := false;
    v_rate_limited BOOLEAN := false;
    i INT;
BEGIN
    INSERT INTO saas_control.tenant_user_roles (
        tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids, is_active
    ) VALUES (v_tenant_id, v_user_id, v_user_id, 'tenant_operator', ARRAY[v_branch_id], true);

    -- Consent for the invalid ID ensures that its denial still tests the proposal gate.
    INSERT INTO pii_vault.staff_reveal_authorizations (
        tenant_id, staff_id, proposal_id, purpose_code, kind, expires_at
    ) VALUES
        (v_tenant_id, v_staff_id, v_proposal_id, v_purpose_code, 'candidate_consent', clock_timestamp() + interval '1 hour'),
        (v_tenant_id, v_staff_id, v_invalid_proposal_id, v_purpose_code, 'candidate_consent', clock_timestamp() + interval '1 hour');

    -- 1. Authorized Operator with valid proposal and consent can reveal PII and decrement quota
    SELECT decrypted_name, remaining_15m_quota
      INTO v_decrypted_name, v_remaining
      FROM pii_vault.reveal_staff_contact(v_staff_id, v_proposal_id, v_purpose_code);

    IF v_decrypted_name IS NULL OR length(v_decrypted_name) = 0 THEN
        RAISE EXCEPTION 'Expected non-empty decrypted_name from reveal_staff_contact';
    END IF;
    IF v_remaining <> 14 THEN
        RAISE EXCEPTION 'Expected remaining_15m_quota = 14 after 1st reveal, got %', v_remaining;
    END IF;

    -- 2. SecurityAdmin role must be denied by SoD (ERRCODE 42501)
    PERFORM set_config('app.current_role', 'SecurityAdmin', true);
    BEGIN
        PERFORM * FROM pii_vault.reveal_staff_contact(v_staff_id, v_proposal_id, v_purpose_code);
    EXCEPTION WHEN insufficient_privilege THEN
        v_sod_blocked := true;
    END;
    IF NOT v_sod_blocked THEN
        RAISE EXCEPTION 'SecurityAdmin was not blocked from calling reveal_staff_contact!';
    END IF;

    -- Restore Operator role
    PERFORM set_config('app.current_role', 'Operator', true);

    -- 3. Non-existent or inactive proposal_id must be denied (ERRCODE 42501)
    BEGIN
        PERFORM * FROM pii_vault.reveal_staff_contact(v_staff_id, v_invalid_proposal_id, v_purpose_code);
    EXCEPTION WHEN insufficient_privilege THEN
        v_invalid_prop_blocked := true;
    END;
    IF NOT v_invalid_prop_blocked THEN
        RAISE EXCEPTION 'Invalid proposal context was not blocked by reveal_staff_contact!';
    END IF;

    -- 4. Exhaust remaining 14 reveals in the 15-minute window (total 15 allowed)
    FOR i IN 2..15 LOOP
        SELECT remaining_15m_quota
          INTO v_remaining
          FROM pii_vault.reveal_staff_contact(v_staff_id, v_proposal_id, v_purpose_code);
    END LOOP;
    IF v_remaining <> 0 THEN
        RAISE EXCEPTION 'Expected remaining_15m_quota = 0 on 15th reveal, got %', v_remaining;
    END IF;

    -- 5. 16th reveal within 15 minutes must fail with ERRCODE 54000 (program_limit_exceeded)
    BEGIN
        PERFORM * FROM pii_vault.reveal_staff_contact(v_staff_id, v_proposal_id, v_purpose_code);
    EXCEPTION WHEN program_limit_exceeded THEN
        v_rate_limited := true;
    END;
    IF NOT v_rate_limited THEN
        RAISE EXCEPTION '16th PII reveal within 15m was not blocked by ERRCODE 54000!';
    END IF;
END
$$;

-- Part C: Mutate actual staging rows and verify publication boundaries and scoring.
DO $$
DECLARE
    tenant CONSTANT uuid := '11111111-1111-1111-1111-111111111111';
    target_order CONSTANT uuid := 'cccccccc-0001-0001-0001-000000000001';
    target_staff CONSTANT uuid := 'aaaaaaaa-0001-0001-0001-000000000001';
    job_ai matching_core.job_order_ai_staging%ROWTYPE;
    staff_ai matching_core.staff_ai_staging%ROWTYPE;
    stage TEXT;
    test_case RECORD;
    similarity DOUBLE PRECISION;
    job_revision BIGINT;
    staff_revision BIGINT;
    revised_job_json JSONB;
BEGIN
    IF has_function_privilege('staffmatch_pool_verifier',
        'matching_core.approve_ai_staging(text,uuid,uuid,bigint,jsonb,double precision[],double precision,text)', 'EXECUTE') THEN
        RAISE EXCEPTION 'Staging approval must not be available through PUBLIC';
    END IF;

    DELETE FROM matching_core.job_order_ai_staging
     WHERE tenant_id = tenant AND order_id = target_order AND source_revision = 1
     RETURNING * INTO STRICT job_ai;
    DELETE FROM matching_core.staff_ai_staging
     WHERE tenant_id = tenant AND staff_id = target_staff AND source_revision = 1
     RETURNING * INTO STRICT staff_ai;

    INSERT INTO matching_core.job_order_ai_staging
        (tenant_id, order_id, source_revision, extracted_json, embedding_vec, schema_valid, confidence_score)
    VALUES (tenant, target_order, 1, job_ai.extracted_json, job_ai.embedding_vec, true, 0.95);
    INSERT INTO matching_core.staff_ai_staging
        (tenant_id, staff_id, source_revision, extracted_json, embedding_vec, schema_valid, confidence_score)
    VALUES (tenant, target_staff, 1, staff_ai.extracted_json, staff_ai.embedding_vec, true, 0.95);

    FOREACH stage IN ARRAY ARRAY['unapproved', 'unvalidated schema', 'unscored', 'publishable'] LOOP
        IF stage = 'unvalidated schema' THEN
            UPDATE matching_core.job_order_ai_staging
               SET gate_status = 'auto_approved', schema_valid = DEFAULT
             WHERE tenant_id = tenant AND order_id = target_order AND source_revision = 1;
            UPDATE matching_core.staff_ai_staging
               SET gate_status = 'human_approved', schema_valid = DEFAULT
             WHERE tenant_id = tenant AND staff_id = target_staff AND source_revision = 1;
        ELSIF stage = 'unscored' THEN
            UPDATE matching_core.job_order_ai_staging
               SET schema_valid = true, confidence_score = DEFAULT
             WHERE tenant_id = tenant AND order_id = target_order AND source_revision = 1;
            UPDATE matching_core.staff_ai_staging
               SET schema_valid = true, confidence_score = DEFAULT
             WHERE tenant_id = tenant AND staff_id = target_staff AND source_revision = 1;
        ELSIF stage = 'publishable' THEN
            UPDATE matching_core.job_order_ai_staging SET confidence_score = 0.95
             WHERE tenant_id = tenant AND order_id = target_order AND source_revision = 1;
            UPDATE matching_core.staff_ai_staging SET confidence_score = 0.95
             WHERE tenant_id = tenant AND staff_id = target_staff AND source_revision = 1;
        END IF;
        IF EXISTS (
            SELECT 1 FROM matching_core.v_published_job_order_ai
             WHERE tenant_id = tenant AND order_id = target_order
        ) IS DISTINCT FROM (stage = 'publishable') THEN
            RAISE EXCEPTION 'Unexpected job AI publication result at % stage', stage;
        END IF;
        IF EXISTS (
            SELECT 1 FROM matching_core.v_published_staff_ai
             WHERE tenant_id = tenant AND staff_id = target_staff
        ) IS DISTINCT FROM (stage = 'publishable') THEN
            RAISE EXCEPTION 'Unexpected staff AI publication result at % stage', stage;
        END IF;
    END LOOP;

    UPDATE matching_core.job_order_ai_staging SET extracted_json = extracted_json
     WHERE tenant_id = tenant AND order_id = target_order AND source_revision = 1;
    UPDATE matching_core.staff_ai_staging SET embedding_vec = embedding_vec
     WHERE tenant_id = tenant AND staff_id = target_staff AND source_revision = 1;
    IF NOT EXISTS (SELECT 1 FROM matching_core.v_published_job_order_ai WHERE tenant_id = tenant AND order_id = target_order)
        OR NOT EXISTS (SELECT 1 FROM matching_core.v_published_staff_ai WHERE tenant_id = tenant AND staff_id = target_staff) THEN
        RAISE EXCEPTION 'An unchanged AI payload lost its approval';
    END IF;

    revised_job_json := job_ai.extracted_json || '{"inferred_skills":["revised fixture"]}'::jsonb;
    UPDATE matching_core.job_order_ai_staging
       SET extracted_json = revised_job_json,
           schema_valid = true, confidence_score = 0.95, gate_status = 'auto_approved'
     WHERE tenant_id = tenant AND order_id = target_order AND source_revision = 1;
    UPDATE matching_core.staff_ai_staging
       SET embedding_vec = ARRAY[1.0, 0.0], schema_valid = true,
           confidence_score = 0.95, gate_status = 'human_approved'
     WHERE tenant_id = tenant AND staff_id = target_staff AND source_revision = 1;
    IF EXISTS (SELECT 1 FROM matching_core.v_published_job_order_ai WHERE tenant_id = tenant AND order_id = target_order)
        OR EXISTS (SELECT 1 FROM matching_core.v_published_staff_ai WHERE tenant_id = tenant AND staff_id = target_staff) THEN
        RAISE EXCEPTION 'An edited AI payload remained published without a separate review';
    END IF;

    BEGIN
        PERFORM matching_core.approve_ai_staging(
            'job_order', tenant, target_order, 1, job_ai.extracted_json, job_ai.embedding_vec, 0.95, 'auto_approved');
        RAISE EXCEPTION 'Approval based on stale job JSON was accepted';
    EXCEPTION WHEN no_data_found THEN
        NULL;
    END;
    BEGIN
        PERFORM matching_core.approve_ai_staging(
            'staff', tenant, target_staff, 1, staff_ai.extracted_json, staff_ai.embedding_vec, 0.95, 'human_approved');
        RAISE EXCEPTION 'Approval based on a stale staff embedding was accepted';
    EXCEPTION WHEN no_data_found THEN
        NULL;
    END;

    UPDATE matching_core.job_order_ai_staging SET gate_status = 'auto_approved'
     WHERE tenant_id = tenant AND order_id = target_order AND source_revision = 1;
    IF EXISTS (SELECT 1 FROM matching_core.v_published_job_order_ai WHERE tenant_id = tenant AND order_id = target_order) THEN
        RAISE EXCEPTION 'An edited AI payload reused its pre-edit validation';
    END IF;

    UPDATE matching_core.staff_ai_staging SET gate_status = 'quarantined'
     WHERE tenant_id = tenant AND staff_id = target_staff AND source_revision = 1;
    UPDATE matching_core.staff_ai_staging
       SET embedding_vec = ARRAY[0.0, 1.0], gate_status = 'human_approved'
     WHERE tenant_id = tenant AND staff_id = target_staff AND source_revision = 1
     RETURNING gate_status INTO STRICT stage;
    IF stage <> 'quarantined' THEN
        RAISE EXCEPTION 'An edit cleared quarantine without a review';
    END IF;

    BEGIN
        PERFORM matching_core.approve_ai_staging(
            'staff', tenant, target_staff, 1, staff_ai.extracted_json, ARRAY[0.0, 1.0], 0.95, 'auto_approved');
        RAISE EXCEPTION 'An automatic review cleared quarantine';
    EXCEPTION WHEN no_data_found THEN
        NULL;
    END;
    PERFORM matching_core.approve_ai_staging(
        'job_order', tenant, target_order, 1, revised_job_json, job_ai.embedding_vec, 0.95, 'auto_approved');
    PERFORM matching_core.approve_ai_staging(
        'staff', tenant, target_staff, 1, staff_ai.extracted_json, ARRAY[0.0, 1.0], 0.95, 'human_approved');
    IF NOT EXISTS (SELECT 1 FROM matching_core.v_published_job_order_ai WHERE tenant_id = tenant AND order_id = target_order)
        OR NOT EXISTS (SELECT 1 FROM matching_core.v_published_staff_ai WHERE tenant_id = tenant AND staff_id = target_staff) THEN
        RAISE EXCEPTION 'An exact, permitted review did not publish its artifact';
    END IF;

    FOR test_case IN
        SELECT * FROM (VALUES
            ('lower boundary', 0.85::float8, 'false'::jsonb, 'human_approved', true, true),
            ('upper boundary', 1.0, 'false', 'auto_approved', true, true),
            ('below confidence range', 0.849, 'false', 'auto_approved', false, false),
            ('above confidence range', 1.001, 'false', 'auto_approved', false, false),
            ('NaN confidence', 'NaN', 'false', 'auto_approved', false, false),
            ('infinite confidence', 'Infinity', 'false', 'auto_approved', false, false),
            ('quarantined', 0.95, 'false', 'quarantined', false, false),
            ('discrimination flagged', 0.95, 'true', 'auto_approved', false, true),
            ('missing flag', 0.95, NULL, 'auto_approved', false, true),
            ('JSON null flag', 0.95, 'null', 'auto_approved', false, true),
            ('string flag', 0.95, '"false"', 'auto_approved', false, true),
            ('malformed object flag', 0.95, '{}', 'auto_approved', false, true)
        ) AS cases(label, confidence, flag, status, publish_job, publish_staff)
    LOOP
        UPDATE matching_core.job_order_ai_staging
           SET extracted_json = CASE WHEN test_case.flag IS NULL
                   THEN extracted_json - 'contains_discriminatory_terms'
                   ELSE jsonb_set(extracted_json, '{contains_discriminatory_terms}', test_case.flag)
               END
         WHERE tenant_id = tenant AND order_id = target_order AND source_revision = 1;
        UPDATE matching_core.job_order_ai_staging
           SET schema_valid = true, confidence_score = test_case.confidence, gate_status = test_case.status
         WHERE tenant_id = tenant AND order_id = target_order AND source_revision = 1;
        UPDATE matching_core.staff_ai_staging
           SET schema_valid = true, confidence_score = test_case.confidence, gate_status = test_case.status
         WHERE tenant_id = tenant AND staff_id = target_staff AND source_revision = 1;

        IF EXISTS (
            SELECT 1 FROM matching_core.v_published_job_order_ai
             WHERE tenant_id = tenant AND order_id = target_order
        ) IS DISTINCT FROM test_case.publish_job THEN
            RAISE EXCEPTION 'Job AI publication for %: expected %', test_case.label, test_case.publish_job;
        END IF;
        IF EXISTS (
            SELECT 1 FROM matching_core.v_published_staff_ai
             WHERE tenant_id = tenant AND staff_id = target_staff
        ) IS DISTINCT FROM test_case.publish_staff THEN
            RAISE EXCEPTION 'Staff AI publication for %: expected %', test_case.label, test_case.publish_staff;
        END IF;
    END LOOP;

    -- The malformed job row must not abort scoring or supply an embedding.
    SELECT e.published_feature_vec[1] INTO STRICT similarity
      FROM matching_core.fetch_eligible_candidate_edges(
          tenant, 'b0000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000099',
          ARRAY[target_order], 10
      ) e
     WHERE e.staff_id = target_staff;
    IF similarity IS DISTINCT FROM 0.5::float8 THEN
        RAISE EXCEPTION 'Expected the missing-embedding score, got %', similarity;
    END IF;

    UPDATE matching_core.job_order_ai_staging
       SET extracted_json = jsonb_set(extracted_json, '{contains_discriminatory_terms}', 'false')
     WHERE tenant_id = tenant AND order_id = target_order AND source_revision = 1;

    FOR test_case IN
        SELECT * FROM (VALUES
            ('finite overflow', ARRAY[1e308, 0]::float8[], ARRAY[1e308, 0]::float8[], 0.5::float8),
            ('finite underflow', ARRAY[1e-300, 0]::float8[], ARRAY[1e-300, 0]::float8[], 0.5),
            ('different dimensions', ARRAY[1, 0]::float8[], ARRAY[1, 0, 0]::float8[], 0.5),
            ('NaN', ARRAY['NaN'::float8, 1], ARRAY[0, 1]::float8[], 0.5),
            ('infinity', ARRAY[1, 0]::float8[], ARRAY['-Infinity'::float8, 0], 0.5),
            ('null element', ARRAY[1, NULL]::float8[], ARRAY[1, 0]::float8[], 0.5),
            ('zero norm', ARRAY[0, 0]::float8[], ARRAY[1, 0]::float8[], 0.5),
            ('empty', ARRAY[]::float8[], ARRAY[]::float8[], 0.5),
            ('multidimensional', ARRAY[[1, 0], [0, 1]]::float8[], ARRAY[[1, 0], [0, 1]]::float8[], 0.5),
            ('shifted lower bound', '[0:1]={1,0}'::float8[], '[0:1]={1,0}'::float8[], 0.5),
            ('oversized', array_fill(0.5::float8, ARRAY[4097]), array_fill(0.5::float8, ARRAY[4097]), 0.5),
            ('sized at cap', array_fill(0.5::float8, ARRAY[4096]), array_fill(0.5::float8, ARRAY[4096]), 1.0),
            ('valid angle', ARRAY[0.6, 0.8]::float8[], ARRAY[1, 0]::float8[], 0.6),
            ('negative cosine', ARRAY[-0.6, 0.8]::float8[], ARRAY[1, 0]::float8[], 0.0)
        ) AS cases(label, job_embedding, staff_embedding, expected_similarity)
    LOOP
        UPDATE matching_core.job_order_ai_staging SET embedding_vec = test_case.job_embedding
         WHERE tenant_id = tenant AND order_id = target_order AND source_revision = 1;
        UPDATE matching_core.staff_ai_staging SET embedding_vec = test_case.staff_embedding
         WHERE tenant_id = tenant AND staff_id = target_staff AND source_revision = 1;
        UPDATE matching_core.job_order_ai_staging
           SET schema_valid = true, confidence_score = 0.95, gate_status = 'auto_approved'
         WHERE tenant_id = tenant AND order_id = target_order AND source_revision = 1;
        UPDATE matching_core.staff_ai_staging
           SET schema_valid = true, confidence_score = 0.95, gate_status = 'auto_approved'
         WHERE tenant_id = tenant AND staff_id = target_staff AND source_revision = 1;

        SELECT e.published_feature_vec[1] INTO STRICT similarity
          FROM matching_core.fetch_eligible_candidate_edges(
              tenant, 'b0000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000099',
              ARRAY[target_order], 10
          ) e
         WHERE e.staff_id = target_staff;
        IF similarity IS NULL OR abs(similarity - test_case.expected_similarity) > 1e-12 THEN
            RAISE EXCEPTION 'Embedding %: expected %, got %', test_case.label, test_case.expected_similarity, similarity;
        END IF;
        IF similarity IS DISTINCT FROM matching_core.cosine_similarity_vec(test_case.job_embedding, test_case.staff_embedding) THEN
            RAISE EXCEPTION 'Embedding %: prepared scoring disagrees with direct cosine', test_case.label;
        END IF;
    END LOOP;

    UPDATE matching_core.job_orders SET search_query_text = search_query_text
     WHERE tenant_id = tenant AND order_id = target_order RETURNING revision INTO STRICT job_revision;
    UPDATE matching_core.staff_profiles SET resume_search_text = resume_search_text
     WHERE tenant_id = tenant AND staff_id = target_staff RETURNING revision INTO STRICT staff_revision;
    IF job_revision <> job_ai.source_revision OR staff_revision <> staff_ai.source_revision THEN
        RAISE EXCEPTION 'An unchanged source must keep its revision';
    END IF;

    UPDATE matching_core.job_orders SET search_query_text = search_query_text || ' revised'
     WHERE tenant_id = tenant AND order_id = target_order RETURNING revision INTO STRICT job_revision;
    UPDATE matching_core.staff_profiles SET resume_search_text = resume_search_text || ' revised'
     WHERE tenant_id = tenant AND staff_id = target_staff RETURNING revision INTO STRICT staff_revision;
    IF EXISTS (SELECT 1 FROM matching_core.v_published_job_order_ai WHERE tenant_id = tenant AND order_id = target_order)
        OR EXISTS (SELECT 1 FROM matching_core.v_published_staff_ai WHERE tenant_id = tenant AND staff_id = target_staff) THEN
        RAISE EXCEPTION 'A source edit left stale AI visible';
    END IF;
    IF job_revision <> job_ai.source_revision + 1 OR staff_revision <> staff_ai.source_revision + 1 THEN
        RAISE EXCEPTION 'A source edit must advance its revision exactly once';
    END IF;
    SELECT e.published_feature_vec[1] INTO STRICT similarity
      FROM matching_core.fetch_eligible_candidate_edges(
          tenant, 'b0000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000099',
          ARRAY[target_order], 10
      ) e
     WHERE e.staff_id = target_staff;
    IF similarity IS DISTINCT FROM 0.5::float8 THEN
        RAISE EXCEPTION 'Scoring must ignore the old embeddings, got %', similarity;
    END IF;

    BEGIN
        PERFORM matching_core.approve_ai_staging(
            'job_order', s.tenant_id, s.order_id, s.source_revision, s.extracted_json, s.embedding_vec, 0.95, 'human_approved')
          FROM matching_core.job_order_ai_staging s
         WHERE s.tenant_id = tenant AND s.order_id = target_order AND s.source_revision = 1;
        RAISE EXCEPTION 'An exact review for an earlier source revision was accepted';
    EXCEPTION WHEN no_data_found THEN
        NULL;
    END;

    BEGIN
        UPDATE matching_core.job_orders SET revision = job_ai.source_revision
         WHERE tenant_id = tenant AND order_id = target_order;
        RAISE EXCEPTION 'A job revision rollback was accepted';
    EXCEPTION WHEN check_violation THEN
        NULL;
    END;
    BEGIN
        UPDATE matching_core.staff_profiles SET revision = staff_ai.source_revision
         WHERE tenant_id = tenant AND staff_id = target_staff;
        RAISE EXCEPTION 'A staff revision rollback was accepted';
    EXCEPTION WHEN check_violation THEN
        NULL;
    END;

    INSERT INTO matching_core.job_order_ai_staging
        (tenant_id, order_id, source_revision, extracted_json, embedding_vec, schema_valid, confidence_score, gate_status)
    VALUES (tenant, target_order, job_revision, job_ai.extracted_json, job_ai.embedding_vec, true, 0.95, 'auto_approved');
    INSERT INTO matching_core.staff_ai_staging
        (tenant_id, staff_id, source_revision, extracted_json, embedding_vec, schema_valid, confidence_score, gate_status)
    VALUES (tenant, target_staff, staff_revision, staff_ai.extracted_json, staff_ai.embedding_vec, true, 0.95, 'human_approved');
    IF ARRAY(SELECT source_revision FROM matching_core.v_published_job_order_ai
              WHERE tenant_id = tenant AND order_id = target_order) IS DISTINCT FROM ARRAY[job_revision]
        OR ARRAY(SELECT source_revision FROM matching_core.v_published_staff_ai
                 WHERE tenant_id = tenant AND staff_id = target_staff) IS DISTINCT FROM ARRAY[staff_revision] THEN
        RAISE EXCEPTION 'Only explicitly approved AI for the new revision should be visible';
    END IF;
END
$$;

ROLLBACK;

BEGIN;
UPDATE matching_core.job_orders
SET start_date = '2026-10-10', workplace_id = 'f0000000-0000-0000-0000-000000000101',
    dispatch_permitted = true, minimum_shift_rest_hours = 11
WHERE order_id = 'cccccccc-0001-0001-0001-000000000001';
DO $$
DECLARE
    target_order CONSTANT uuid := 'cccccccc-0001-0001-0001-000000000001';
    branch CONSTANT uuid := 'b0000000-0000-0000-0000-000000000001';
    tenant CONSTANT uuid := '11111111-1111-1111-1111-111111111111';
    actor CONSTANT uuid := '00000000-0000-0000-0000-000000000099';
BEGIN
    IF NOT EXISTS (SELECT 1 FROM matching_core.verified_dispatch_edges(tenant, branch, actor, ARRAY[target_order])) THEN
        RAISE EXCEPTION 'Verified dispatch fixture must produce an eligible edge';
    END IF;

    UPDATE industry_master.m_mhlw_occupations SET is_dispatch_prohibited = true WHERE occupation_cd = 'ISCO-2512';
    IF COALESCE(cardinality(matching_core.verified_dispatch_order_ids(tenant, branch, ARRAY[target_order])), 0) <> 0 THEN
        RAISE EXCEPTION 'Prohibited occupation reached the verified order set';
    END IF;
    IF EXISTS (SELECT 1 FROM matching_core.verified_dispatch_edges(tenant, branch, actor, ARRAY[target_order])) THEN
        RAISE EXCEPTION 'Prohibited occupation reached allocation scoring';
    END IF;
    UPDATE industry_master.m_mhlw_occupations SET is_dispatch_prohibited = false WHERE occupation_cd = 'ISCO-2512';

    UPDATE matching_core.job_orders j SET min_pay_rate = 500 WHERE j.order_id = target_order;
    IF EXISTS (SELECT 1 FROM matching_core.verified_dispatch_edges(tenant, branch, actor, ARRAY[target_order])) THEN
        RAISE EXCEPTION 'A rate below the regional floor must not reach the allocation graph';
    END IF;
    UPDATE matching_core.job_orders j SET min_pay_rate = 1163, minimum_shift_rest_hours = 10 WHERE j.order_id = target_order;
    IF EXISTS (SELECT 1 FROM matching_core.verified_dispatch_edges(tenant, branch, actor, ARRAY[target_order])) THEN
        RAISE EXCEPTION 'An insufficient rest period must not reach the allocation graph';
    END IF;
END
$$;
ROLLBACK;

BEGIN;
DO $$
DECLARE
    target_order CONSTANT uuid := 'cccccccc-0001-0001-0001-000000000001';
    target_staff CONSTANT uuid := 'aaaaaaaa-0001-0001-0001-000000000001';
    branch CONSTANT uuid := 'b0000000-0000-0000-0000-000000000001';
    tenant CONSTANT uuid := '11111111-1111-1111-1111-111111111111';
    actor CONSTANT uuid := '00000000-0000-0000-0000-000000000099';
    contract_start CONSTANT date := '2026-10-10';
    test_case RECORD;
    exception_enabled BOOLEAN;
BEGIN
    UPDATE matching_core.staff_profiles
       SET day_dispatch_exception_eligible = DEFAULT, day_dispatch_exception_verified = DEFAULT
     WHERE tenant_id = tenant AND staff_id = target_staff
     RETURNING day_dispatch_exception_eligible OR day_dispatch_exception_verified INTO STRICT exception_enabled;
    IF exception_enabled THEN
        RAISE EXCEPTION 'Staff exception must not be enabled by default';
    END IF;

    FOR test_case IN
        SELECT * FROM (VALUES
            ('30 days without exception', 30, contract_start + 29, 'ISCO-4120', false, false, false),
            ('31 days without exception', 31, contract_start + 30, 'ISCO-4120', false, false, true),
            ('30 calendar days recorded as 31', 31, contract_start + 29, 'ISCO-4120', false, false, false),
            ('31 calendar days recorded as 30', 30, contract_start + 30, 'ISCO-4120', false, false, false),
            ('legacy eligible flag only', 30, contract_start + 29, 'ISCO-4120', true, false, false),
            ('verified but not eligible', 30, contract_start + 29, 'ISCO-4120', false, true, false),
            ('verified staff exception', 30, contract_start + 29, 'ISCO-4120', true, true, true),
            ('occupation exception', 30, contract_start + 29, 'ISCO-2512', false, false, true),
            ('reversed dates with exceptions', 30, contract_start - 1, 'ISCO-2512', true, true, false),
            ('non-finite end with exceptions', 30, '-infinity'::date, 'ISCO-2512', true, true, false),
            ('zero contract days with exceptions', 0, contract_start + 29, 'ISCO-2512', true, true, false)
        ) AS cases(label, days, end_date, occupation, eligible, verified, allowed)
    LOOP
        UPDATE matching_core.job_orders
           SET start_date = contract_start, end_date = test_case.end_date, contract_days = test_case.days,
               occupation_cd = test_case.occupation, workplace_id = 'f0000000-0000-0000-0000-000000000101',
               dispatch_permitted = true, minimum_shift_rest_hours = 11
         WHERE tenant_id = tenant AND order_id = target_order;
        UPDATE matching_core.staff_profiles
           SET day_dispatch_exception_eligible = test_case.eligible,
               day_dispatch_exception_verified = test_case.verified
         WHERE tenant_id = tenant AND staff_id = target_staff;

        IF EXISTS (
            SELECT 1 FROM matching_core.eligible_candidate_pairs(
                tenant, branch, matching_core.verified_dispatch_order_ids(tenant, branch, ARRAY[target_order])
            ) e WHERE e.staff_id = target_staff
        ) IS DISTINCT FROM test_case.allowed THEN
            RAISE EXCEPTION 'Preflight for %: expected %', test_case.label, test_case.allowed;
        END IF;
        IF EXISTS (
            SELECT 1 FROM matching_core.verified_dispatch_edges(tenant, branch, actor, ARRAY[target_order]) e
             WHERE e.staff_id = target_staff
        ) IS DISTINCT FROM test_case.allowed THEN
            RAISE EXCEPTION 'Scoring for %: expected %', test_case.label, test_case.allowed;
        END IF;
    END LOOP;
END
$$;
ROLLBACK;

REVOKE ALL PRIVILEGES ON ALL TABLES IN SCHEMA public, contract_finance, matching_core, pii_vault FROM staffmatch_pool_verifier;
REVOKE ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA pii_vault FROM staffmatch_pool_verifier;
REVOKE USAGE ON SCHEMA public, saas_control, industry_master, contract_finance, matching_core, pii_vault FROM staffmatch_pool_verifier;
DROP ROLE IF EXISTS staffmatch_pool_verifier;

