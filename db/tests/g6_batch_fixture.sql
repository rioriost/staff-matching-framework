-- Synthetic only. Load after migrations, seeds, and production_api_fixture.sql
-- in a disposable PostgreSQL 17 database. It uses none of branches 1-8.
\set ON_ERROR_STOP on

DO $fixture$
DECLARE
    v_tenant CONSTANT uuid := '11111111-1111-1111-1111-111111111111';
    v_branch CONSTANT uuid := 'b0000000-0000-0000-0000-000000000009';
    v_actor CONSTANT uuid := '00000000-0000-0000-0000-000000000092';
    v_start CONSTANT date := '2026-10-10';
    v_order_count CONSTANT int := 500;
    v_rows bigint;
BEGIN
    PERFORM set_config('app.current_tenant_id', v_tenant::text, true);
    IF EXISTS (SELECT FROM matching_core.job_orders WHERE tenant_id = v_tenant AND branch_id = v_branch)
       OR EXISTS (SELECT FROM matching_core.staff_profiles WHERE tenant_id = v_tenant AND branch_id = v_branch)
       OR EXISTS (
           SELECT FROM saas_control.tenant_user_roles
           WHERE tenant_id = v_tenant AND (user_id = v_actor OR v_branch = ANY(assigned_branch_ids))
       ) THEN
        RAISE EXCEPTION 'G6 fixture requires an unused branch and actor';
    END IF;

    INSERT INTO saas_control.tenant_user_roles
        (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids, is_active)
    VALUES (v_tenant, v_actor, v_actor, 'tenant_operator', ARRAY[v_branch], true);

    WITH groups AS (
        SELECT n, format('b6500000-0000-4000-8000-%s', lpad(n::text, 12, '0'))::uuid AS order_id
        FROM generate_series(1, v_order_count) AS g(n)
    ), inserted AS (
        INSERT INTO matching_core.job_orders (
            tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title,
            work_station_cd, occupation_cd, min_pay_rate, max_pay_rate, bill_rate,
            start_date, end_date, contract_days, headcount_limit, required_qual_codes,
            search_query_text, status, workplace_id, dispatch_permitted, minimum_shift_rest_hours
        )
        SELECT o.tenant_id, g.order_id, v_branch, o.client_id, o.org_unit_id,
               'G6-BATCH-JOB-' || g.n, 'Synthetic G6 batch order',
               o.work_station_cd, o.occupation_cd, o.min_pay_rate, o.max_pay_rate, o.bill_rate,
               v_start, o.end_date, o.end_date - v_start + 1, 1,
               o.required_qual_codes || ARRAY['g6batchqual' || g.n], 'g6batchterm' || g.n, 'open',
               w.workplace_id, true, 11
        FROM matching_core.job_orders o
        JOIN contract_finance.client_workplaces w
          ON w.tenant_id = o.tenant_id AND w.client_company_id = o.client_id
         AND w.workplace_id = 'f0000000-0000-0000-0000-000000000101'
        CROSS JOIN groups g
        WHERE o.tenant_id = v_tenant AND o.order_id = 'cccccccc-0001-0001-0001-000000000001'
        RETURNING tenant_id, order_id, revision
    )
    INSERT INTO matching_core.job_order_ai_staging
        (tenant_id, order_id, source_revision, extracted_json, embedding_vec, schema_valid, confidence_score, gate_status)
    SELECT i.tenant_id, i.order_id, i.revision, '{"contains_discriminatory_terms":false}',
           CASE WHEN g.n % 2 = 1 THEN ARRAY[1, 0] ELSE ARRAY[0, 1] END::float8[],
           true, 0.95, 'auto_approved'
    FROM inserted i JOIN groups g USING (order_id);
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows <> v_order_count THEN
        RAISE EXCEPTION 'G6 fixture expected % jobs with current AI rows, inserted %', v_order_count, v_rows;
    END IF;

    -- Each group qualifies for its own and the next order, wrapping the last to the first.
    -- The 32/32/8/8 sizes expose any accidental top-50 truncation while preserving 10,000 staff.
    WITH slots AS (
        SELECT n, lane, (n % v_order_count) + 1 AS next_n,
               format('b6600000-0000-4000-8000-%s', lpad((100*n + lane)::text, 12, '0'))::uuid AS staff_id
        FROM generate_series(1, v_order_count) AS g(n)
        CROSS JOIN LATERAL generate_series(1, CASE WHEN n % 4 IN (1, 2) THEN 32 ELSE 8 END) AS s(lane)
    ), inserted AS (
        INSERT INTO matching_core.staff_profiles (
            tenant_id, staff_id, branch_id, display_code, masked_name, nearest_station_cd,
            station_walk_minutes, max_commute_minutes, desired_min_wage, available_from,
            availability_status, verified_qual_codes, resume_search_text
        )
        SELECT s.tenant_id, slot.staff_id, v_branch, format('G6-BATCH-STAFF-%s-%s', slot.n, slot.lane),
               'Synthetic G6 staff', s.nearest_station_cd, s.station_walk_minutes, s.max_commute_minutes,
               s.desired_min_wage, s.available_from, 'available',
               s.verified_qual_codes || ARRAY['g6batchqual' || slot.n, 'g6batchqual' || slot.next_n],
               CASE WHEN slot.lane = 1 THEN 'g6batchterm' || slot.n ELSE 'g6batchother' END
        FROM matching_core.staff_profiles s CROSS JOIN slots slot
        WHERE s.tenant_id = v_tenant AND s.staff_id = 'aaaaaaaa-0001-0001-0001-000000000001'
        RETURNING tenant_id, staff_id, revision
    )
    INSERT INTO matching_core.staff_ai_staging
        (tenant_id, staff_id, source_revision, extracted_json, embedding_vec, schema_valid, confidence_score, gate_status)
    SELECT i.tenant_id, i.staff_id, i.revision, '{}',
           CASE WHEN slot.lane <> 1 THEN ARRAY[-1, -1]
                WHEN slot.n % 2 = 1 THEN ARRAY[1, 0]
                ELSE ARRAY[0, 1] END::float8[],
           true, 0.95, 'auto_approved'
    FROM inserted i JOIN slots slot USING (staff_id);
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows <> 10000 THEN
        RAISE EXCEPTION 'G6 fixture expected 10000 staff with current AI rows, inserted %', v_rows;
    END IF;
END;
$fixture$;
