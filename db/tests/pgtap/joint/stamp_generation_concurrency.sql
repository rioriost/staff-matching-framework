-- Disposable migrated and seeded PostgreSQL 17 only. This test commits fixtures.
\set ON_ERROR_STOP on
\set fixture_dsn ''
\getenv fixture_dsn TEST_DATABASE_URL
SELECT length(:'fixture_dsn') > 0 AS fixture_dsn_set \gset
\if :fixture_dsn_set
\else
DO $$ BEGIN RAISE EXCEPTION 'TEST_DATABASE_URL must name the disposable fixture database'; END $$;
\endif

SELECT plan(3);

BEGIN;
CREATE EXTENSION dblink;
CREATE ROLE staffmatch_stamp_write_fixture NOLOGIN NOSUPERUSER NOBYPASSRLS;
GRANT staffmatch_fenced_runtime TO staffmatch_stamp_write_fixture WITH INHERIT TRUE, SET FALSE;
GRANT USAGE ON SCHEMA saas_control, matching_core TO staffmatch_stamp_write_fixture;
-- No production login gets UPDATE. Exercise the same RLS write fence explicitly.
GRANT SELECT, UPDATE (title) ON matching_core.job_orders TO staffmatch_stamp_write_fixture;

INSERT INTO saas_control.tenants (tenant_id, tenant_slug, company_legal_name, dispatch_license_no,
    license_valid_until, plan_tier, status)
VALUES ('fc000000-0000-0000-0000-000000000001', 'stamp-race-fixture', 'Synthetic', 'Fixture',
        DATE '2099-01-01', 'standard', 'active');
INSERT INTO saas_control.tenant_placements (tenant_id, isolation_mode, horizondb_writer_host,
    horizondb_reader_host, horizondb_database_name, blob_account_url, blob_container_prefix,
    servicebus_namespace, keyvault_key_uri, entra_uami_client_id)
VALUES ('fc000000-0000-0000-0000-000000000001', 'shared_rls', 'writer.invalid', 'reader.invalid',
        'stamp-race', 'https://blob.invalid', 'test', 'bus.invalid', 'https://key.invalid',
        'fc000000-0000-0000-0000-000000000001');
INSERT INTO matching_core.job_orders (tenant_id, order_id, branch_id, client_id, org_unit_id, job_code,
    title, work_station_cd, occupation_cd, min_pay_rate, max_pay_rate, bill_rate, start_date, end_date, contract_days)
SELECT id, id, id, id, id, 'STAMP-RACE', 'Synthetic', 'ST-TOKYO', 'ISCO-2512',
    1500, 1600, 2000, DATE '2099-01-01', DATE '2099-02-01', 32
FROM (VALUES ('fc000000-0000-0000-0000-000000000001'::uuid)) AS fixture(id);
COMMIT;

CREATE FUNCTION pg_temp.wait_stamp_blocker(blocker integer, waiting integer) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    deadline timestamptz := clock_timestamp() + interval '5 seconds';
BEGIN
    LOOP
        EXIT WHEN blocker = ANY(pg_blocking_pids(waiting));
        IF clock_timestamp() >= deadline THEN
            RAISE EXCEPTION 'Stamp fixture did not observe the expected row lock wait';
        END IF;
        PERFORM pg_sleep(0.02);
    END LOOP;
END;
$$;

CREATE FUNCTION pg_temp.verify_stamp_races(dsn text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    tenant CONSTANT uuid := 'fc000000-0000-0000-0000-000000000001';
    job_read CONSTANT text := format('SELECT count(*) FROM matching_core.job_orders WHERE tenant_id = %L', tenant);
    job_write CONSTANT text := format('UPDATE matching_core.job_orders SET title = ''Fixture updated'' WHERE tenant_id = %L', tenant);
    delete_placement CONSTANT text := format('DELETE FROM saas_control.tenant_placements WHERE tenant_id = %L', tenant);
    data_pid integer;
    cutover_pid integer;
    count_rows bigint;
    command_tag text;
    stale_denied boolean := false;
BEGIN
    PERFORM dblink_connect('stamp_data', dsn);
    PERFORM dblink_connect('stamp_cutover', dsn);
    PERFORM dblink_exec('stamp_data', 'SET statement_timeout = ''15s''');
    PERFORM dblink_exec('stamp_cutover', 'SET statement_timeout = ''15s''');
    SELECT pid INTO STRICT data_pid FROM dblink('stamp_data', 'SELECT pg_backend_pid()') AS r(pid integer);
    SELECT pid INTO STRICT cutover_pid FROM dblink('stamp_cutover', 'SELECT pg_backend_pid()') AS r(pid integer);
    PERFORM dblink_exec('stamp_data', 'SET ROLE staffmatch_stamp_write_fixture');
    PERFORM dblink_exec('stamp_data', format('SET app.current_tenant_id = %L', tenant));
    PERFORM dblink_exec('stamp_data', 'SET app.current_stamp_id = ''shared''');

    -- The SQL policy itself enforces the generation; no BFF/helper call precedes the read.
    SELECT n INTO STRICT count_rows FROM dblink('stamp_data', job_read) AS r(n bigint);
    IF count_rows <> 0 OR dblink_exec('stamp_data', job_write) <> 'UPDATE 0' THEN
        RAISE EXCEPTION 'An unbound generation reached tenant data';
    END IF;

    PERFORM dblink_exec('stamp_data', 'BEGIN ISOLATION LEVEL REPEATABLE READ');
    PERFORM dblink_exec('stamp_data', 'SET LOCAL app.placement_generation = ''1''');
    SELECT n INTO STRICT count_rows FROM dblink('stamp_data', job_read) AS r(n bigint);
    IF count_rows <> 1 OR dblink_send_query('stamp_cutover', format(
        'UPDATE saas_control.tenant_placements SET horizondb_writer_host = ''replacement.invalid'' WHERE tenant_id = %L', tenant
    )) <> 1 THEN
        RAISE EXCEPTION 'Could not start local route replacement after a read';
    END IF;
    PERFORM pg_temp.wait_stamp_blocker(data_pid, cutover_pid);
    PERFORM dblink_exec('stamp_data', 'COMMIT');
    SELECT tag INTO STRICT command_tag FROM dblink_get_result('stamp_cutover') AS r(tag text);
    PERFORM FROM dblink_get_result('stamp_cutover') AS r(tag text);
    IF command_tag <> 'UPDATE 1' THEN
        RAISE EXCEPTION 'Replacement did not advance after reader commit';
    END IF;

    PERFORM dblink_exec('stamp_data', 'SET app.placement_generation = ''1''');
    SELECT n INTO STRICT count_rows FROM dblink('stamp_data', job_read) AS r(n bigint);
    IF count_rows <> 0 OR dblink_exec('stamp_data', job_write) <> 'UPDATE 0' THEN
        RAISE EXCEPTION 'Old generation survived local route replacement';
    END IF;

    -- Reverse ordering: the caller's RR snapshot can see the old row, but its
    -- locking SELECT must wait and then abort rather than accept that snapshot.
    PERFORM dblink_exec('stamp_cutover', 'BEGIN');
    PERFORM dblink_exec('stamp_cutover', format(
        'UPDATE saas_control.tenant_placements SET isolation_mode = ''deployment_stamp'' WHERE tenant_id = %L', tenant));
    PERFORM dblink_exec('stamp_data', 'BEGIN ISOLATION LEVEL REPEATABLE READ');
    PERFORM dblink_exec('stamp_data', 'SET LOCAL app.placement_generation = ''2''');
    PERFORM FROM dblink('stamp_data', 'SELECT pg_current_snapshot()::text') AS r(snapshot text);
    IF dblink_send_query('stamp_data', job_read) <> 1 THEN
        RAISE EXCEPTION 'Could not start old-snapshot read';
    END IF;
    PERFORM pg_temp.wait_stamp_blocker(cutover_pid, data_pid);
    PERFORM dblink_exec('stamp_cutover', 'COMMIT');
    BEGIN
        PERFORM FROM dblink_get_result('stamp_data') AS r(n bigint);
    EXCEPTION WHEN serialization_failure THEN
        stale_denied := true;
    END;
    PERFORM FROM dblink_get_result('stamp_data') AS r(n bigint);
    PERFORM dblink_exec('stamp_data', 'ROLLBACK');
    IF NOT stale_denied THEN
        RAISE EXCEPTION 'Old-snapshot read did not fail with serialization_failure';
    END IF;
    PERFORM dblink_exec('stamp_data', 'SET app.placement_generation = ''3''');
    SELECT n INTO STRICT count_rows FROM dblink('stamp_data', job_read) AS r(n bigint);
    IF count_rows <> 0 OR dblink_exec('stamp_data', job_write) <> 'UPDATE 0' THEN
        RAISE EXCEPTION 'Dedicated placement was accessible from the shared role';
    END IF;

    -- A data write also orders before placement deletion. Production has no
    -- write endpoint; this permission was granted only to the fixture role.
    PERFORM dblink_exec('stamp_cutover', format(
        'UPDATE saas_control.tenant_placements SET isolation_mode = ''shared_rls'' WHERE tenant_id = %L', tenant));
    PERFORM dblink_exec('stamp_data', 'BEGIN ISOLATION LEVEL REPEATABLE READ');
    PERFORM dblink_exec('stamp_data', 'SET LOCAL app.placement_generation = ''4''');
    IF dblink_exec('stamp_data', job_write) <> 'UPDATE 1' OR
       dblink_send_query('stamp_cutover', delete_placement) <> 1 THEN
        RAISE EXCEPTION 'Could not start placement deletion after a write';
    END IF;
    PERFORM pg_temp.wait_stamp_blocker(data_pid, cutover_pid);
    PERFORM dblink_exec('stamp_data', 'COMMIT');
    SELECT tag INTO STRICT command_tag FROM dblink_get_result('stamp_cutover') AS r(tag text);
    PERFORM FROM dblink_get_result('stamp_cutover') AS r(tag text);
    IF command_tag <> 'DELETE 1' THEN
        RAISE EXCEPTION 'Deletion did not advance after writer commit';
    END IF;

    PERFORM dblink_disconnect('stamp_cutover');
    PERFORM dblink_disconnect('stamp_data');
END;
$$;

SELECT pg_temp.verify_stamp_races(:'fixture_dsn');
SELECT pass('The database fence serializes independent reads and writes against route replacement and deletion');

BEGIN;
DO $$
DECLARE
    tenant CONSTANT uuid := 'fc000000-0000-0000-0000-000000000001';
BEGIN
    BEGIN
        INSERT INTO saas_control.tenant_placements (tenant_id, isolation_mode, placement_generation,
            horizondb_writer_host, horizondb_reader_host, horizondb_database_name, blob_account_url,
            blob_container_prefix, servicebus_namespace, keyvault_key_uri, entra_uami_client_id)
        VALUES (tenant, 'shared_rls', 4, 'writer.invalid', 'reader.invalid', 'stamp-race',
            'https://blob.invalid', 'test', 'bus.invalid', 'https://key.invalid', tenant);
        RAISE EXCEPTION 'Placement deletion allowed reusing the old generation';
    EXCEPTION WHEN check_violation THEN
        IF SQLERRM <> 'Placement generation was already issued' THEN
            RAISE;
        END IF;
    END;
    INSERT INTO saas_control.tenant_placements (tenant_id, isolation_mode, placement_generation,
        horizondb_writer_host, horizondb_reader_host, horizondb_database_name, blob_account_url,
        blob_container_prefix, servicebus_namespace, keyvault_key_uri, entra_uami_client_id)
    VALUES (tenant, 'shared_rls', 5, 'writer.invalid', 'reader.invalid', 'stamp-race',
        'https://blob.invalid', 'test', 'bus.invalid', 'https://key.invalid', tenant);
    BEGIN
        UPDATE saas_control.tenant_placements SET placement_generation = 4 WHERE tenant_id = tenant;
        RAISE EXCEPTION 'Replacement allowed lowering its generation';
    EXCEPTION WHEN check_violation THEN
        IF SQLERRM <> 'Placement tenant identity and generation cannot be reassigned or rolled back' THEN
            RAISE;
        END IF;
    END;
END;
$$;
SELECT pass('Replacement cannot revive a deleted generation or lower a current one');
SET LOCAL ROLE staffmatch_stamp_write_fixture;
SET LOCAL app.current_tenant_id = 'fc000000-0000-0000-0000-000000000001';
SET LOCAL app.current_stamp_id = 'shared';
DO $$
DECLARE
    affected bigint;
BEGIN
    PERFORM set_config('app.placement_generation', '4', true);
    IF EXISTS (SELECT FROM matching_core.job_orders) THEN
        RAISE EXCEPTION 'Superseded route survived deletion and replacement';
    END IF;
    UPDATE matching_core.job_orders SET title = 'Stale';
    GET DIAGNOSTICS affected = ROW_COUNT;
    IF affected <> 0 THEN
        RAISE EXCEPTION 'Superseded route could write after replacement';
    END IF;
    PERFORM set_config('app.placement_generation', '5', true);
    IF (SELECT title FROM matching_core.job_orders) IS DISTINCT FROM 'Fixture updated' THEN
        RAISE EXCEPTION 'Fresh generation cannot see the last committed write';
    END IF;
END;
$$;
RESET ROLE;
SELECT pass('Only the fresh generation can see the last committed write after replacement');
DELETE FROM saas_control.tenants WHERE tenant_id = 'fc000000-0000-0000-0000-000000000001';
DELETE FROM saas_control.placement_generation_history WHERE tenant_id = 'fc000000-0000-0000-0000-000000000001';
DROP OWNED BY staffmatch_stamp_write_fixture;
DROP ROLE staffmatch_stamp_write_fixture;
DROP EXTENSION dblink;
COMMIT;

SELECT * FROM finish();
