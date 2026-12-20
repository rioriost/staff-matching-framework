-- Destructive: use two distinct disposable, migrated and seeded PG17 databases.
-- The psql connection is STAMP_SOURCE_DATABASE_URL; dblink uses both URLs.
\set ON_ERROR_STOP on
\getenv source_dsn STAMP_SOURCE_DATABASE_URL
\getenv target_dsn STAMP_TARGET_DATABASE_URL
\if :{?source_dsn}
\else
DO $$ BEGIN RAISE EXCEPTION 'STAMP_SOURCE_DATABASE_URL is required'; END $$;
\endif
\if :{?target_dsn}
\else
DO $$ BEGIN RAISE EXCEPTION 'STAMP_TARGET_DATABASE_URL is required'; END $$;
\endif
\set oracle `jq -cs 'if length == 1 then .[0] else error("expected one oracle document") end' -- "$STAMP_CUTOVER_ORACLE_PATH"`

CREATE EXTENSION IF NOT EXISTS dblink;
CREATE TEMP TABLE stamp_checkpoints AS
SELECT * FROM jsonb_to_recordset(:'oracle'::jsonb)
AS o("case" text, source_open boolean, target_open boolean, route_cases jsonb);

CREATE FUNCTION pg_temp.reject_stamp(
    link text, command text, expected_state text DEFAULT '55000', query boolean DEFAULT true
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    BEGIN
        IF query THEN
            PERFORM FROM dblink(link, command) AS r(value text);
        ELSE
            PERFORM dblink_exec(link, command);
        END IF;
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE <> expected_state THEN RAISE; END IF;
        RETURN;
    END;
    RAISE EXCEPTION 'Invalid Stamp cutover operation was accepted on %: %', link, command;
END;
$$;

CREATE FUNCTION pg_temp.wait_stamp_lock(waiter integer, holders integer[], observer text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    deadline timestamptz := clock_timestamp() + interval '5 seconds';
    blocked boolean;
BEGIN
    LOOP
        IF observer IS NULL THEN
            blocked := pg_blocking_pids(waiter) && holders;
        ELSE
            SELECT waiting INTO STRICT blocked FROM dblink(observer,
                format('SELECT pg_blocking_pids(%s) && %L::integer[]', waiter, holders)) AS r(waiting boolean);
        END IF;
        EXIT WHEN blocked;
        IF clock_timestamp() >= deadline THEN
            RAISE EXCEPTION 'Stamp transition did not wait for the expected holders';
        END IF;
        PERFORM pg_sleep(0.02);
    END LOOP;
END;
$$;

CREATE FUNCTION pg_temp.check_stamp_access(scenario text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    expected stamp_checkpoints;
    actual_source boolean;
    actual_target boolean;
    probe CONSTANT text := $probe$
        SELECT EXISTS (
            SELECT FROM matching_core.job_orders
            WHERE tenant_id = '11111111-1111-1111-1111-111111111111'
              AND order_id = 'cccccccc-0001-0001-0001-000000000001'
        )
    $probe$;
BEGIN
    SELECT * INTO STRICT expected FROM stamp_checkpoints WHERE "case" = scenario;
    SELECT visible INTO STRICT actual_source FROM dblink('old_client', probe) AS result(visible boolean);
    SELECT visible INTO STRICT actual_target FROM dblink('new_client', probe) AS result(visible boolean);
    IF (actual_source, actual_target) IS DISTINCT FROM (expected.source_open, expected.target_open) THEN
        RAISE EXCEPTION 'Stamp access diverges from oracle (%): source %, target %', scenario, actual_source, actual_target;
    END IF;
END;
$$;

CREATE FUNCTION pg_temp.configure_stamp_link(
    link text, role_name text, generation bigint DEFAULT NULL, stamp text DEFAULT 'shared'
)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM dblink_exec(link, format('SET ROLE %I', role_name));
    PERFORM dblink_exec(link, 'SET statement_timeout = ''15s''');
    IF generation IS NOT NULL THEN
        PERFORM dblink_exec(link, 'SET app.current_tenant_id = ''11111111-1111-1111-1111-111111111111''');
        PERFORM dblink_exec(link, format('SET app.placement_generation = %L', generation));
        PERFORM dblink_exec(link, format('SET app.current_stamp_id = %L', stamp));
    END IF;
END;
$$;

CREATE FUNCTION pg_temp.check_stamp_routes(scenario text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    vector record;
    link text;
    tenant uuid;
    routed boolean;
    visible boolean;
    checked integer := 0;
BEGIN
    FOR vector IN
        SELECT v.* FROM stamp_checkpoints
        CROSS JOIN LATERAL jsonb_to_recordset(route_cases)
            AS v("database" text, tenant text, stamp text, generation bigint, allowed boolean)
        WHERE "case" = scenario
    LOOP
        link := CASE vector."database" WHEN 'source' THEN 'route_source' WHEN 'target' THEN 'route_target' END;
        tenant := CASE vector.tenant
            WHEN 'primary' THEN '11111111-1111-1111-1111-111111111111'
            WHEN 'other' THEN 'fcd20000-0000-0000-0000-000000000003'
        END;
        IF link IS NULL OR tenant IS NULL OR vector.stamp IS NULL OR vector.allowed IS NULL THEN
            RAISE EXCEPTION 'Invalid routing vector: %', vector;
        END IF;
        PERFORM dblink_exec(link, format('SET app.current_tenant_id = %L', tenant));
        PERFORM dblink_exec(link, format('SET app.placement_generation = %L', vector.generation));
        PERFORM dblink_exec(link, format('SET app.current_stamp_id = %L', vector.stamp));
        SELECT allowed INTO STRICT routed FROM dblink(link, format(
            'SELECT saas_control.lock_routed_placement(%L,%L,%L)', tenant, vector.generation, vector.stamp
        )) AS result(allowed boolean);
        SELECT allowed INTO STRICT visible FROM dblink(link, format(
            'SELECT EXISTS (SELECT FROM matching_core.job_orders WHERE tenant_id = %L)', tenant
        )) AS result(allowed boolean);
        IF routed IS DISTINCT FROM vector.allowed OR visible IS DISTINCT FROM vector.allowed THEN
            RAISE EXCEPTION 'Routed lock/RLS diverges for % / %: %/%', scenario, vector, routed, visible;
        END IF;
        checked := checked + 1;
    END LOOP;
    IF checked <> 14 THEN
        RAISE EXCEPTION 'Expected 14 route cases for %, found %', scenario, checked;
    END IF;
END;
$$;

CREATE FUNCTION pg_temp.run_stamp_cross_database(source_dsn text, target_dsn text)
RETURNS void LANGUAGE plpgsql AS $test$
DECLARE
    source_id CONSTANT uuid := 'fcd00000-0000-0000-0000-000000000001';
    target_id CONSTANT uuid := 'fcd00000-0000-0000-0000-000000000002';
    transfer CONSTANT uuid := 'fcd10000-0000-0000-0000-000000000001';
    unrelated_transfer CONSTANT uuid := 'fcd10000-0000-0000-0000-000000000002';
    tenant CONSTANT uuid := '11111111-1111-1111-1111-111111111111';
    other_tenant CONSTANT uuid := '22222222-2222-2222-2222-222222222222';
    neighbor CONSTANT uuid := 'fcd20000-0000-0000-0000-000000000003';
    sample_order CONSTANT uuid := 'cccccccc-0001-0001-0001-000000000001';
    fixture_key CONSTANT bytea := sha256(convert_to('local disposable fixture only', 'UTF8'));
    request_seal CONSTANT text := format('SELECT saas_control.seal_stamp_source(%L)::text', transfer);
    export_receipt CONSTANT text := format('SELECT saas_control.export_stamp_fence_receipt(%L)', transfer);
    source_receipt bytea;
    replay_receipt bytea;
    fake_receipt CONSTANT bytea := sha256('\x'::bytea);
    read_pid integer;
    write_pid integer;
    seal_pid integer;
    loader_pid integer;
    activator_pid integer;
    manifest bytea;
    copied_manifest bytea;
    data_text text;
    source_membership jsonb;
    source_candidate_snapshot jsonb;
    source_candidate_evaluation jsonb;
    member CONSTANT uuid := 'fcd20000-0000-0000-0000-000000000004';
    candidate_snapshot CONSTANT uuid := 'fcd20000-0000-0000-0000-000000000005';
    snapshot_query CONSTANT text := format('SELECT saas_control.stamp_copy_manifest(%L)', transfer);
    activate text;
    target_generation bigint;
    link text;
    setup_link text;
    visible boolean;
BEGIN
    PERFORM dblink_connect('source_owner', source_dsn);
    PERFORM dblink_connect('target_owner', target_dsn);
    FOREACH setup_link IN ARRAY ARRAY['source_owner', 'target_owner'] LOOP
        -- Both DSNs may also refer to different databases in the same cluster.
        PERFORM dblink_exec(setup_link, $roles$
            DO $$ BEGIN
                IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'staffmatch_cutover_orchestrator_fixture') THEN
                    CREATE ROLE staffmatch_cutover_orchestrator_fixture NOLOGIN NOSUPERUSER NOBYPASSRLS;
                    CREATE ROLE staffmatch_cutover_data_fixture NOLOGIN NOSUPERUSER NOBYPASSRLS;
                    GRANT staffmatch_fenced_runtime TO staffmatch_cutover_data_fixture WITH INHERIT TRUE, SET FALSE;
                END IF;
            END $$
        $roles$);
        PERFORM dblink_exec(setup_link,
            'GRANT USAGE ON SCHEMA saas_control TO staffmatch_cutover_orchestrator_fixture');
        PERFORM dblink_exec(setup_link,
            'GRANT USAGE ON SCHEMA saas_control, matching_core TO staffmatch_cutover_data_fixture');
        PERFORM dblink_exec(setup_link,
            'GRANT SELECT, UPDATE (title) ON matching_core.job_orders TO staffmatch_cutover_data_fixture');
        -- Both databases seed independently. Give copied fixture timestamps
        -- the same values; the manifest still checks these columns.
        PERFORM dblink_exec(setup_link, format($timestamps$
            UPDATE public.operator_weight_profiles SET updated_at = '2026-01-01T00:00:00Z' WHERE tenant_id = %1$L;
            UPDATE public.tenant_wasm_plugins SET created_at = '2026-01-01T00:00:00Z' WHERE tenant_id = %1$L;
            UPDATE matching_core.staff_profiles SET updated_at = '2026-01-01T00:00:00Z' WHERE tenant_id = %1$L;
            UPDATE matching_core.job_orders SET updated_at = '2026-01-01T00:00:00Z' WHERE tenant_id = %1$L;
            UPDATE matching_core.job_order_ai_staging SET validated_at = '2026-01-01T00:00:00Z' WHERE tenant_id = %1$L;
            UPDATE matching_core.staff_ai_staging SET validated_at = '2026-01-01T00:00:00Z' WHERE tenant_id = %1$L;
            UPDATE matching_core.match_proposals SET updated_at = '2026-01-01T00:00:00Z' WHERE tenant_id = %1$L;
            UPDATE pii_vault.staff_pii_identities SET updated_at = '2026-01-01T00:00:00Z' WHERE tenant_id = %1$L
        $timestamps$, tenant));
        PERFORM dblink_exec(setup_link, format($neighbor$
            INSERT INTO saas_control.tenants (tenant_id, tenant_slug, company_legal_name, dispatch_license_no,
                license_valid_until, plan_tier, status)
            VALUES (%1$L, 'stamp-neighbor-fixture', 'Routing fixture', 'Fixture',
                DATE '2099-01-01', 'standard', 'active');
            INSERT INTO saas_control.tenant_placements (tenant_id, isolation_mode, horizondb_writer_host,
                horizondb_reader_host, horizondb_database_name, blob_account_url, blob_container_prefix,
                servicebus_namespace, keyvault_key_uri, entra_uami_client_id)
            SELECT %1$L, 'shared_rls', horizondb_writer_host, horizondb_reader_host, horizondb_database_name,
                blob_account_url, 'neighbor-fixture', servicebus_namespace, keyvault_key_uri, %1$L
            FROM saas_control.tenant_placements WHERE tenant_id = %2$L;
            INSERT INTO matching_core.job_orders (tenant_id, order_id, branch_id, client_id, org_unit_id, job_code,
                title, work_station_cd, occupation_cd, min_pay_rate, max_pay_rate, bill_rate,
                start_date, end_date, contract_days)
            SELECT %1$L, order_id, branch_id, client_id, org_unit_id, 'ROUTING-NEIGHBOR', 'Synthetic neighbor',
                work_station_cd, occupation_cd, min_pay_rate, max_pay_rate, bill_rate, start_date, end_date, contract_days
            FROM matching_core.job_orders WHERE tenant_id = %2$L AND order_id = %3$L
        $neighbor$, neighbor, tenant, sample_order));
    END LOOP;
    PERFORM dblink_exec('source_owner', 'GRANT EXECUTE ON FUNCTION saas_control.seal_stamp_source(uuid),
        saas_control.export_stamp_fence_receipt(uuid) TO staffmatch_cutover_orchestrator_fixture');
    PERFORM dblink_exec('target_owner', 'GRANT EXECUTE ON FUNCTION saas_control.activate_stamp_target(uuid,bytea,bytea)
        TO staffmatch_cutover_orchestrator_fixture');

    PERFORM dblink_exec('source_owner', format('INSERT INTO saas_control.stamp_cutover_authority (authority_id) VALUES (%L)', source_id));
    PERFORM dblink_exec('target_owner', format(
        'INSERT INTO saas_control.stamp_cutover_authority (authority_id, dedicated_tenant_id) VALUES (%L,%L)', target_id, tenant));
    PERFORM dblink_exec('target_owner', format(
        'UPDATE saas_control.tenant_placements SET isolation_mode = ''deployment_stamp'' WHERE tenant_id = %L', tenant));
    FOREACH setup_link IN ARRAY ARRAY['source_owner', 'target_owner'] LOOP
        PERFORM FROM dblink(setup_link, format(
            'SELECT saas_control.prepare_stamp_cutover(%L,%L,%L,%L,1,3,%L)::text',
            transfer, tenant, source_id, target_id, fixture_key
        )) AS result(value text);
    END LOOP;
    PERFORM FROM dblink('target_owner', format(
        'SELECT saas_control.prepare_stamp_cutover(%L,%L,%L,%L,1,3,%L)::text',
        unrelated_transfer, other_tenant, source_id, target_id, fixture_key
    )) AS result(value text);
    PERFORM dblink_exec('source_owner', format($membership$
        INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code)
        VALUES (%L,%L,%L,'tenant_operator')
    $membership$, tenant, member, member));
    PERFORM dblink_exec('source_owner', format($snapshot$
        INSERT INTO matching_core.candidate_score_snapshots (
            tenant_id, snapshot_id, branch_id, order_id, order_revision,
            staff_id, staff_revision, operator_id, model_version, score_bp, observations, hybrid_rrf_score
        ) VALUES (%L, %L, 'b0000000-0000-0000-0000-000000000001', %L, 1,
            'aaaaaaaa-0001-0001-0001-000000000001', 1, %L, 'dispatch-rrf-graph-v1', 5000,
            ARRAY[0.5, 1.2, 0.5, 0.5, 0.5], 0.02)
    $snapshot$, tenant, candidate_snapshot, sample_order, member));
    PERFORM dblink_exec('source_owner', format(
        'INSERT INTO matching_core.candidate_evaluations (tenant_id, snapshot_id, verdict, reason_code)
         VALUES (%L, %L, ''REJECT'', ''COMMUTE'')', tenant, candidate_snapshot));

    PERFORM dblink_connect('old_client', source_dsn);
    PERFORM dblink_connect('old_writer', source_dsn);
    PERFORM dblink_connect('new_client', target_dsn);
    PERFORM dblink_connect('route_source', source_dsn);
    PERFORM dblink_connect('route_target', target_dsn);
    PERFORM dblink_connect('sealer', source_dsn);
    PERFORM dblink_connect('activator', target_dsn);
    PERFORM pg_temp.configure_stamp_link('old_client', 'staffmatch_cutover_data_fixture', 1);
    PERFORM pg_temp.configure_stamp_link('old_writer', 'staffmatch_cutover_data_fixture', 1);
    PERFORM pg_temp.configure_stamp_link('new_client', 'staffmatch_cutover_data_fixture', 3, target_id::text);
    PERFORM pg_temp.configure_stamp_link('route_source', 'staffmatch_cutover_data_fixture');
    PERFORM pg_temp.configure_stamp_link('route_target', 'staffmatch_cutover_data_fixture');
    PERFORM pg_temp.configure_stamp_link('sealer', 'staffmatch_cutover_orchestrator_fixture');
    PERFORM pg_temp.configure_stamp_link('activator', 'staffmatch_cutover_orchestrator_fixture');

    PERFORM pg_temp.check_stamp_access('staged');
    PERFORM pg_temp.check_stamp_routes('staged');
    PERFORM pg_temp.reject_stamp('new_client',
        format('SELECT saas_control.lock_shared_placement(%L,3)', tenant), '42501');
    PERFORM pg_temp.reject_stamp('new_client',
        'SELECT dedicated_tenant_id FROM saas_control.stamp_cutover_authority', '42501');
    PERFORM pg_temp.reject_stamp('new_client',
        'UPDATE saas_control.stamp_cutover_authority SET dedicated_tenant_id = NULL', '42501', false);
    PERFORM pg_temp.reject_stamp('new_client',
        'DELETE FROM saas_control.stamp_cutover_plans', '42501', false);
    PERFORM pg_temp.reject_stamp('new_client',
        'SELECT singleton FROM saas_control.stamp_routing_guard', '42501');
    PERFORM pg_temp.reject_stamp('new_client', snapshot_query, '42501');
    PERFORM pg_temp.reject_stamp('source_owner', snapshot_query);
    PERFORM pg_temp.reject_stamp('sealer', export_receipt);
    PERFORM pg_temp.reject_stamp('activator', format(
        'SELECT saas_control.activate_stamp_target(%L,%L,%L)', transfer, fake_receipt, fake_receipt));
    PERFORM pg_temp.reject_stamp('target_owner', format(
        'UPDATE saas_control.tenant_placements SET isolation_mode = ''shared_rls'' WHERE tenant_id = %L', tenant),
        '55000', false);
    PERFORM pg_temp.reject_stamp('activator', 'SELECT receipt_key FROM saas_control.stamp_cutover_plans', '42501');
    PERFORM pg_temp.reject_stamp('activator', format(
        'SELECT saas_control.verify_stamp_target(%L,%L,%L)::text', transfer, fake_receipt, fake_receipt), '42501');
    PERFORM pg_temp.reject_stamp('old_client', request_seal, '42501');

    -- Same-transaction callers and other sessions cannot export a tentative
    -- seal. Losing the source transaction before commit leaves source open.
    PERFORM dblink_exec('sealer', 'BEGIN');
    PERFORM FROM dblink('sealer', request_seal) AS r(value text);
    PERFORM dblink_exec('sealer', 'SAVEPOINT before_export');
    PERFORM pg_temp.reject_stamp('sealer', export_receipt);
    PERFORM dblink_exec('sealer', 'ROLLBACK TO SAVEPOINT before_export');
    PERFORM pg_temp.reject_stamp('source_owner', snapshot_query);
    PERFORM pg_temp.reject_stamp('source_owner', export_receipt);
    PERFORM dblink_exec('sealer', 'ROLLBACK');
    PERFORM pg_temp.check_stamp_access('source_aborted');
    PERFORM pg_temp.check_stamp_routes('source_aborted');

    SELECT pid INTO STRICT read_pid FROM dblink('old_client', 'SELECT pg_backend_pid()') AS r(pid integer);
    SELECT pid INTO STRICT write_pid FROM dblink('old_writer', 'SELECT pg_backend_pid()') AS r(pid integer);
    SELECT pid INTO STRICT seal_pid FROM dblink('sealer', 'SELECT pg_backend_pid()') AS r(pid integer);
    PERFORM dblink_exec('old_client', 'BEGIN ISOLATION LEVEL REPEATABLE READ');
    PERFORM pg_temp.check_stamp_access('staged');
    PERFORM dblink_exec('old_writer', 'BEGIN ISOLATION LEVEL REPEATABLE READ');
    PERFORM dblink_exec('sealer', 'BEGIN');
    IF dblink_exec('old_writer', format(
        'UPDATE matching_core.job_orders SET title = ''Stamp fixture last committed source write'' WHERE order_id = %L',
        sample_order
    )) <> 'UPDATE 1' OR dblink_send_query('sealer', request_seal) <> 1 THEN
        RAISE EXCEPTION 'Could not start source cutover with open read and write holders';
    END IF;
    PERFORM pg_temp.wait_stamp_lock(seal_pid, ARRAY[read_pid, write_pid]);
    PERFORM dblink_exec('old_client', 'COMMIT');
    PERFORM pg_temp.wait_stamp_lock(seal_pid, ARRAY[write_pid]);
    PERFORM dblink_exec('old_writer', 'COMMIT');
    PERFORM FROM dblink_get_result('sealer') AS r(value text);
    PERFORM FROM dblink_get_result('sealer') AS r(value text);
    PERFORM pg_temp.reject_stamp('source_owner', export_receipt);
    -- Exercise the exporter's WAL flush barrier even if its caller overrides
    -- the recommended synchronous source commit setting.
    PERFORM dblink_exec('sealer', 'SET LOCAL synchronous_commit = off');
    PERFORM dblink_exec('sealer', 'COMMIT');
    PERFORM pg_temp.check_stamp_access('source_committed');
    PERFORM pg_temp.check_stamp_routes('source_committed');

    -- Reconnect the orchestrator after losing the seal acknowledgment; the
    -- durable source can only re-export the same proof, never resume access.
    PERFORM dblink_disconnect('sealer');
    PERFORM dblink_connect('sealer', source_dsn);
    PERFORM pg_temp.configure_stamp_link('sealer', 'staffmatch_cutover_orchestrator_fixture');
    PERFORM FROM dblink('sealer', request_seal) AS r(value text);
    SELECT receipt INTO STRICT source_receipt FROM dblink('sealer', export_receipt) AS r(receipt bytea);
    SELECT receipt INTO STRICT replay_receipt FROM dblink('source_owner', export_receipt) AS r(receipt bytea);
    IF source_receipt IS DISTINCT FROM replay_receipt THEN RAISE EXCEPTION 'Source receipt changed on retry'; END IF;
    PERFORM pg_temp.reject_stamp('source_owner', format(
        'UPDATE saas_control.tenant_placements SET isolation_mode = ''shared_rls'' WHERE tenant_id = %L', tenant),
        '55000', false);
    PERFORM pg_temp.reject_stamp('source_owner', format(
        'DELETE FROM saas_control.tenant_placements WHERE tenant_id = %L', tenant), '55000', false);
    PERFORM pg_temp.reject_stamp('source_owner', format(
        'UPDATE saas_control.stamp_cutover_plans SET phase = ''source-ready'', transition_xid = NULL WHERE transfer_id = %L',
        transfer), '55000', false);
    PERFORM pg_temp.reject_stamp('source_owner', format(
        'DELETE FROM saas_control.stamp_cutover_plans WHERE transfer_id = %L', transfer), '55000', false);
    PERFORM dblink_exec('old_client', 'SET app.placement_generation = ''3''');
    PERFORM pg_temp.check_stamp_access('awaiting_verification');
    PERFORM pg_temp.check_stamp_routes('awaiting_verification');
    IF dblink_exec('old_writer', format(
        'UPDATE matching_core.job_orders SET title = ''Stale'' WHERE order_id = %L', sample_order
    )) <> 'UPDATE 0' THEN
        RAISE EXCEPTION 'A stale write reached the sealed source';
    END IF;

    SELECT title INTO STRICT data_text FROM dblink('source_owner', format(
        'SELECT title FROM matching_core.job_orders WHERE tenant_id = %L AND order_id = %L', tenant, sample_order
    )) AS r(title text);
    SELECT digest INTO STRICT manifest FROM dblink('source_owner', snapshot_query) AS r(digest bytea);
    activate := format('SELECT saas_control.activate_stamp_target(%L,%L,%L)', transfer, source_receipt, manifest);
    PERFORM pg_temp.reject_stamp('activator', activate);
    PERFORM pg_temp.reject_stamp('target_owner', format(
        'SELECT saas_control.verify_stamp_target(%L,%L,%L)::text', unrelated_transfer, source_receipt, manifest));
    PERFORM pg_temp.reject_stamp('target_owner', format(
        'SELECT saas_control.verify_stamp_target(%L,%L,%L)::text', transfer,
        set_byte(source_receipt, 31, get_byte(source_receipt, 31) # 1), manifest));
    PERFORM pg_temp.reject_stamp('target_owner', format(
        'SELECT saas_control.verify_stamp_target(%L,%L,%L)::text', transfer, source_receipt, manifest));
    PERFORM pg_temp.check_stamp_access('awaiting_verification');

    -- Copy the final job and a membership that did not exist on the target.
    -- The job alone must not satisfy verification or open the target.
    PERFORM dblink_exec('target_owner', format('UPDATE matching_core.job_orders SET title = %L
        WHERE tenant_id = %L AND order_id = %L', data_text, tenant, sample_order));
    PERFORM pg_temp.reject_stamp('target_owner', format(
        'SELECT saas_control.verify_stamp_target(%L,%L,%L)::text', transfer, source_receipt, manifest));
    SELECT row_data INTO STRICT source_membership FROM dblink('source_owner', format(
        'SELECT to_jsonb(m) FROM saas_control.tenant_user_roles m WHERE tenant_id = %L AND user_id = %L',
        tenant, member)) AS r(row_data jsonb);
    PERFORM dblink_exec('target_owner', format(
        'INSERT INTO saas_control.tenant_user_roles SELECT * FROM jsonb_populate_record(NULL::saas_control.tenant_user_roles, %L)',
        source_membership));
    PERFORM pg_temp.reject_stamp('target_owner', format(
        'SELECT saas_control.verify_stamp_target(%L,%L,%L)::text', transfer, source_receipt, manifest));
    SELECT row_data INTO STRICT source_candidate_snapshot FROM dblink('source_owner', format(
        'SELECT to_jsonb(s) FROM matching_core.candidate_score_snapshots s WHERE tenant_id = %L AND snapshot_id = %L',
        tenant, candidate_snapshot)) AS r(row_data jsonb);
    PERFORM dblink_exec('target_owner', format(
        'INSERT INTO matching_core.candidate_score_snapshots SELECT *
         FROM jsonb_populate_record(NULL::matching_core.candidate_score_snapshots, %L)',
        source_candidate_snapshot));
    PERFORM pg_temp.reject_stamp('target_owner', format(
        'SELECT saas_control.verify_stamp_target(%L,%L,%L)::text', transfer, source_receipt, manifest));
    SELECT row_data INTO STRICT source_candidate_evaluation FROM dblink('source_owner', format(
        'SELECT to_jsonb(e) FROM matching_core.candidate_evaluations e WHERE tenant_id = %L AND snapshot_id = %L',
        tenant, candidate_snapshot)) AS r(row_data jsonb);
    PERFORM dblink_exec('target_owner', format(
        'INSERT INTO matching_core.candidate_evaluations SELECT *
         FROM jsonb_populate_record(NULL::matching_core.candidate_evaluations, %L)',
        source_candidate_evaluation));
    PERFORM dblink_exec('target_owner', format(
        'UPDATE matching_core.job_orders SET title = %L WHERE tenant_id = %L', 'Neighbor need not match', neighbor));
    PERFORM dblink_exec('target_owner', 'SET TIME ZONE ''Asia/Tokyo''');
    SELECT digest INTO STRICT copied_manifest FROM dblink('target_owner', snapshot_query) AS r(digest bytea);
    IF manifest IS DISTINCT FROM copied_manifest OR data_text <> 'Stamp fixture last committed source write' THEN
        RAISE EXCEPTION 'Target copy did not capture the tenant snapshot';
    END IF;
    PERFORM FROM dblink('target_owner', format('SELECT saas_control.verify_stamp_target(%L,%L,%L)::text',
        transfer, source_receipt, copied_manifest)) AS r(value text);
    PERFORM pg_temp.reject_stamp('activator', format(
        'SELECT saas_control.activate_stamp_target(%L,%L,%L)', transfer, source_receipt, fake_receipt));
    PERFORM dblink_exec('activator', 'BEGIN ISOLATION LEVEL REPEATABLE READ');
    PERFORM pg_temp.reject_stamp('activator', activate);
    PERFORM dblink_exec('activator', 'ROLLBACK');

    -- Activation must wait for a running loader and use a new snapshot
    -- after it commits, not the valid snapshot from before the lock wait.
    SELECT pid INTO STRICT loader_pid FROM dblink('target_owner', 'SELECT pg_backend_pid()') AS r(pid integer);
    SELECT pid INTO STRICT activator_pid FROM dblink('activator', 'SELECT pg_backend_pid()') AS r(pid integer);
    PERFORM dblink_exec('target_owner', 'BEGIN');
    PERFORM dblink_exec('target_owner', format('UPDATE saas_control.tenant_user_roles SET is_active = false
        WHERE tenant_id = %L AND user_id = %L', tenant, member));
    IF dblink_send_query('activator', activate) <> 1 THEN
        RAISE EXCEPTION 'Could not start activation behind the target loader';
    END IF;
    PERFORM pg_temp.wait_stamp_lock(activator_pid, ARRAY[loader_pid], 'new_client');
    PERFORM dblink_exec('target_owner', 'COMMIT');
    BEGIN
        PERFORM FROM dblink_get_result('activator') AS r(generation bigint);
        RAISE EXCEPTION 'Target activation accepted a changed copy';
    EXCEPTION WHEN SQLSTATE '55000' THEN
        IF SQLERRM <> 'Staged Stamp data does not match the source manifest' THEN RAISE; END IF;
    END;
    PERFORM FROM dblink_get_result('activator') AS r(generation bigint);
    PERFORM pg_temp.check_stamp_access('verified');
    PERFORM dblink_exec('target_owner', format('UPDATE saas_control.tenant_user_roles SET is_active = true
        WHERE tenant_id = %L AND user_id = %L', tenant, member));
    PERFORM pg_temp.check_stamp_access('verified');
    PERFORM pg_temp.check_stamp_routes('verified');

    PERFORM dblink_exec('activator', 'BEGIN');
    PERFORM FROM dblink('activator', activate) AS r(generation bigint);
    -- Simulate losing the coordinator mid-transaction; the target's local
    -- activation rolls back without undoing the source's committed fence.
    PERFORM dblink_disconnect('activator');
    PERFORM pg_temp.check_stamp_access('target_aborted');
    PERFORM pg_temp.check_stamp_routes('target_aborted');
    PERFORM dblink_connect('activator', target_dsn);
    PERFORM pg_temp.configure_stamp_link('activator', 'staffmatch_cutover_orchestrator_fixture');
    SELECT generation INTO STRICT target_generation FROM dblink('activator', activate) AS r(generation bigint);
    IF target_generation <> 3 THEN RAISE EXCEPTION 'Wrong generation was activated'; END IF;
    PERFORM pg_temp.check_stamp_access('target_committed');
    PERFORM pg_temp.check_stamp_routes('target_committed');

    PERFORM dblink_disconnect('activator');
    PERFORM dblink_connect('activator', target_dsn);
    PERFORM pg_temp.configure_stamp_link('activator', 'staffmatch_cutover_orchestrator_fixture');
    SELECT generation INTO STRICT target_generation FROM dblink('activator', activate) AS r(generation bigint);
    IF target_generation <> 3 THEN RAISE EXCEPTION 'Replay changed the activated generation'; END IF;
    PERFORM pg_temp.check_stamp_access('restarted');
    PERFORM pg_temp.check_stamp_routes('restarted');
    PERFORM dblink_exec('new_client', 'SET app.placement_generation = ''1''');
    IF dblink_exec('new_client', format(
        'UPDATE matching_core.job_orders SET title = ''Stale'' WHERE order_id = %L', sample_order
    )) <> 'UPDATE 0' THEN
        RAISE EXCEPTION 'Target admitted an old-generation write';
    END IF;
    PERFORM dblink_exec('new_client', 'SET app.placement_generation = ''3''');
    PERFORM dblink_exec('new_client', 'SET app.current_stamp_id = ''shared''');
    IF dblink_exec('new_client', format(
        'UPDATE matching_core.job_orders SET title = ''Wrong Stamp'' WHERE order_id = %L', sample_order
    )) <> 'UPDATE 0' THEN
        RAISE EXCEPTION 'Target admitted a shared write at the dedicated generation';
    END IF;
    PERFORM dblink_exec('new_client', format('SET app.current_stamp_id = %L', target_id));
    IF dblink_exec('new_client', format(
        'UPDATE matching_core.job_orders SET title = ''Stamp fixture target active'' WHERE order_id = %L', sample_order
    )) <> 'UPDATE 1' THEN
        RAISE EXCEPTION 'Target did not admit the new-generation write';
    END IF;

    -- Even if an operator unsets the target binding, an active dedicated plan
    -- must never make this database serve shared traffic for another tenant.
    PERFORM dblink_exec('target_owner', 'BEGIN');
    PERFORM dblink_exec('target_owner', 'UPDATE saas_control.stamp_cutover_authority SET dedicated_tenant_id = NULL');
    PERFORM dblink_exec('target_owner', 'SET LOCAL ROLE staffmatch_cutover_data_fixture');
    PERFORM dblink_exec('target_owner', format('SET LOCAL app.current_tenant_id = %L', neighbor));
    PERFORM dblink_exec('target_owner', 'SET LOCAL app.placement_generation = ''1''');
    PERFORM dblink_exec('target_owner', 'SET LOCAL app.current_stamp_id = ''shared''');
    SELECT allowed INTO STRICT visible FROM dblink('target_owner',
        format('SELECT saas_control.lock_routed_placement(%L,1,''shared'') OR EXISTS (SELECT FROM matching_core.job_orders)', neighbor)
    ) AS result(allowed boolean);
    IF visible THEN RAISE EXCEPTION 'Misconfigured active target served shared tenant data'; END IF;
    PERFORM dblink_exec('target_owner', 'ROLLBACK');

    -- A stale RR snapshot cannot ignore an authority change, even on a
    -- completely different placement than the tenant bound by the edit.
    PERFORM dblink_exec('route_source', 'BEGIN ISOLATION LEVEL REPEATABLE READ');
    PERFORM FROM dblink('route_source', 'SELECT pg_current_snapshot()::text') AS r(snapshot text);
    PERFORM dblink_exec('source_owner', format(
        'UPDATE saas_control.stamp_cutover_authority SET dedicated_tenant_id = %L', tenant));
    PERFORM pg_temp.reject_stamp('route_source', format(
        'SELECT saas_control.lock_routed_placement(%L,1,''shared'')', neighbor), '40001');
    PERFORM dblink_exec('route_source', 'ROLLBACK');
    PERFORM dblink_exec('source_owner', 'UPDATE saas_control.stamp_cutover_authority SET dedicated_tenant_id = NULL');

    FOREACH link IN ARRAY ARRAY['source_owner', 'target_owner', 'old_client', 'old_writer', 'new_client',
        'route_source', 'route_target', 'sealer', 'activator'] LOOP
        PERFORM dblink_disconnect(link);
    END LOOP;
END;
$test$;

SELECT pg_temp.run_stamp_cross_database(:'source_dsn', :'target_dsn');
\echo [PASS] Cross-database Stamp cutover drains readers and writers, checks the staged tenant snapshot at activation, and fails closed on handoff rollback.
