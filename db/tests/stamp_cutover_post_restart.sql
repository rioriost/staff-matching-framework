-- Run after restarting the disposable databases used by stamp_cutover_cross_database.sql.
\set ON_ERROR_STOP on
\getenv target_dsn STAMP_TARGET_DATABASE_URL
\if :{?target_dsn}
\else
DO $$ BEGIN RAISE EXCEPTION 'STAMP_TARGET_DATABASE_URL is required'; END $$;
\endif

CREATE FUNCTION pg_temp.check_durable_stamp_cutover(target_dsn text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    tenant CONSTANT uuid := '11111111-1111-1111-1111-111111111111';
    transfer CONSTANT uuid := 'fcd10000-0000-0000-0000-000000000001';
    manifest CONSTANT bytea := sha256(convert_to('Stamp fixture last committed source write', 'UTF8'));
    receipt bytea;
    generation bigint;
    title text;
BEGIN
    receipt := saas_control.export_stamp_fence_receipt(transfer);
    SET LOCAL ROLE staffmatch_cutover_data_fixture;
    PERFORM set_config('app.current_tenant_id', tenant::text, true);
    PERFORM set_config('app.current_stamp_id', 'shared', true);
    PERFORM set_config('app.placement_generation', '1', true);
    IF EXISTS (SELECT FROM matching_core.job_orders WHERE tenant_id = tenant) THEN
        RAISE EXCEPTION 'Source reopened at the old generation after restart';
    END IF;
    PERFORM set_config('app.placement_generation', '3', true);
    IF EXISTS (SELECT FROM matching_core.job_orders WHERE tenant_id = tenant) THEN
        RAISE EXCEPTION 'Source opened at the target generation after restart';
    END IF;
    RESET ROLE;

    PERFORM dblink_connect('durable_target', target_dsn);
    PERFORM dblink_exec('durable_target', 'SET ROLE staffmatch_cutover_data_fixture');
    PERFORM dblink_exec('durable_target', format('SET app.current_tenant_id = %L', tenant));
    PERFORM dblink_exec('durable_target', 'SET app.placement_generation = ''3''');
    PERFORM dblink_exec('durable_target', 'SET app.current_stamp_id = ''fcd00000-0000-0000-0000-000000000002''');
    SELECT value INTO STRICT title FROM dblink('durable_target',
        'SELECT title FROM matching_core.job_orders WHERE order_id = ''cccccccc-0001-0001-0001-000000000001'''
    ) AS result(value text);
    IF title <> 'Stamp fixture target active' THEN RAISE EXCEPTION 'Target lost its committed data'; END IF;
    PERFORM dblink_exec('durable_target', 'RESET ROLE');
    PERFORM dblink_exec('durable_target', 'SET ROLE staffmatch_cutover_orchestrator_fixture');
    SELECT n INTO STRICT generation FROM dblink('durable_target', format(
        'SELECT saas_control.activate_stamp_target(%L,%L,%L)', transfer, receipt, manifest
    )) AS result(n bigint);
    IF generation <> 3 THEN RAISE EXCEPTION 'Target changed generation on replay after restart'; END IF;
    PERFORM dblink_disconnect('durable_target');
END;
$$;

SELECT pg_temp.check_durable_stamp_cutover(:'target_dsn');
\echo [PASS] A restart using the committed data retains the source fence and target generation.
