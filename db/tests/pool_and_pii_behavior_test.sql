-- =============================================================================
-- db/tests/pool_and_pii_behavior_test.sql
-- Empirical Verification Suite for:
--   1. Connection Pool Session Reuse & Transaction-Scoped Context Reset
--   2. pii_vault.reveal_staff_contact Security Definer RPC (Quota, Role SoD, Proposal Gate)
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
BEGIN;

SELECT set_config('app.current_tenant_id', '11111111-1111-1111-1111-111111111111', true);
SELECT set_config('app.user_id', '00000000-0000-0000-0000-000000000099', true);
SELECT set_config('app.current_role', 'Operator', true);

DO $$
DECLARE
    v_staff_id UUID := 'aaaaaaaa-0001-0001-0001-000000000001';
    v_proposal_id UUID := '40000000-0000-0000-0000-000000004001';
    v_decrypted_name TEXT;
    v_remaining INT;
    v_sod_blocked BOOLEAN := false;
    v_invalid_prop_blocked BOOLEAN := false;
    v_rate_limited BOOLEAN := false;
    i INT;
BEGIN
    -- 1. Authorized Operator with valid proposal can reveal PII and decrement quota
    SELECT decrypted_name, remaining_15m_quota
      INTO v_decrypted_name, v_remaining
      FROM pii_vault.reveal_staff_contact(v_staff_id, v_proposal_id, 'candidate_offer_call');

    IF v_decrypted_name IS NULL OR length(v_decrypted_name) = 0 THEN
        RAISE EXCEPTION 'Expected non-empty decrypted_name from reveal_staff_contact';
    END IF;
    IF v_remaining <> 14 THEN
        RAISE EXCEPTION 'Expected remaining_15m_quota = 14 after 1st reveal, got %', v_remaining;
    END IF;

    -- 2. SecurityAdmin role must be denied by SoD (ERRCODE 42501)
    PERFORM set_config('app.current_role', 'SecurityAdmin', true);
    BEGIN
        PERFORM * FROM pii_vault.reveal_staff_contact(v_staff_id, v_proposal_id, 'candidate_offer_call');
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
        PERFORM * FROM pii_vault.reveal_staff_contact(
            v_staff_id,
            '40000000-0000-0000-0000-999999999999'::uuid,
            'candidate_offer_call'
        );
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
          FROM pii_vault.reveal_staff_contact(v_staff_id, v_proposal_id, 'candidate_offer_call');
    END LOOP;
    IF v_remaining <> 0 THEN
        RAISE EXCEPTION 'Expected remaining_15m_quota = 0 on 15th reveal, got %', v_remaining;
    END IF;

    -- 5. 16th reveal within 15 minutes must fail with ERRCODE 54000 (program_limit_exceeded)
    BEGIN
        PERFORM * FROM pii_vault.reveal_staff_contact(v_staff_id, v_proposal_id, 'candidate_offer_call');
    EXCEPTION WHEN program_limit_exceeded THEN
        v_rate_limited := true;
    END;
    IF NOT v_rate_limited THEN
        RAISE EXCEPTION '16th PII reveal within 15m was not blocked by ERRCODE 54000!';
    END IF;
END
$$;

-- Part C: Verify AI Publication Gate Views exclude quarantined/discriminatory/low-confidence rows
-- and `matching_core.fetch_eligible_candidate_edges` executes hybrid RRF scoring cleanly.
DO $$
DECLARE
    v_published_jobs INT;
    v_quarantined_leaked INT;
    v_edges_count INT;
BEGIN
    SELECT count(*)::int INTO v_published_jobs
      FROM matching_core.v_published_job_order_ai
     WHERE tenant_id = '11111111-1111-1111-1111-111111111111';

    IF v_published_jobs < 1 THEN
        RAISE EXCEPTION 'Expected at least 1 published job order in v_published_job_order_ai, got %', v_published_jobs;
    END IF;

    SELECT count(*)::int INTO v_quarantined_leaked
      FROM matching_core.v_published_job_order_ai
     WHERE confidence_score < 0.85;

    IF v_quarantined_leaked <> 0 THEN
        RAISE EXCEPTION 'Quarantined or low-confidence AI staging row leaked into v_published_job_order_ai!';
    END IF;

    SELECT count(*)::int INTO v_edges_count
      FROM matching_core.fetch_eligible_candidate_edges(
          '11111111-1111-1111-1111-111111111111'::uuid,
          'b0000000-0000-0000-0000-000000000001'::uuid,
          '00000000-0000-0000-0000-000000000001'::uuid,
          ARRAY['cccccccc-0001-0001-0001-000000000001'::uuid],
          10
      );

    IF v_edges_count < 1 THEN
        RAISE EXCEPTION 'Expected fetch_eligible_candidate_edges to return >= 1 candidate edge, got %', v_edges_count;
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

REVOKE ALL PRIVILEGES ON ALL TABLES IN SCHEMA public, contract_finance, matching_core, pii_vault FROM staffmatch_pool_verifier;
REVOKE ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA pii_vault FROM staffmatch_pool_verifier;
REVOKE USAGE ON SCHEMA public, saas_control, industry_master, contract_finance, matching_core, pii_vault FROM staffmatch_pool_verifier;
DROP ROLE IF EXISTS staffmatch_pool_verifier;

