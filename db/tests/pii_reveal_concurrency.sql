-- This test commits synthetic fixtures. Run only against a disposable migrated and seeded database.
\set fixture_dsn ''
\getenv fixture_dsn TEST_DATABASE_URL
SELECT length(:'fixture_dsn') > 0 AS fixture_dsn_set \gset
\if :fixture_dsn_set
\else
DO $$ BEGIN RAISE EXCEPTION 'TEST_DATABASE_URL must name the disposable fixture database'; END $$;
\endif

\set tenant '11111111-1111-1111-1111-111111111111'
\set staff 'aaaaaaaa-0001-0001-0001-000000000001'
\set order_id 'cccccccc-0001-0001-0001-000000000001'
\set branch 'b0000000-0000-0000-0000-000000000001'
SELECT gen_random_uuid() AS proposal, gen_random_uuid() AS authorization \gset

BEGIN;
CREATE EXTENSION dblink;
CREATE ROLE staffmatch_pii_race_fixture NOLOGIN NOSUPERUSER NOBYPASSRLS;
GRANT USAGE ON SCHEMA pii_vault TO staffmatch_pii_race_fixture;
GRANT EXECUTE ON FUNCTION pii_vault.reveal_staff_contact(uuid, uuid, text, uuid) TO staffmatch_pii_race_fixture;

CREATE TEMP TABLE pii_race_cases AS
SELECT commit_first, gen_random_uuid() AS actor, :'tenant'::uuid AS tenant,
       :'staff'::uuid AS staff, :'proposal'::uuid AS proposal, :'authorization'::uuid AS authorization
FROM (VALUES (true), (false)) AS scenarios(commit_first);

INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids)
SELECT tenant, actor, actor, 'tenant_operator', ARRAY[:'branch']::uuid[] FROM pii_race_cases;

INSERT INTO matching_core.match_proposals (tenant_id, proposal_id, order_id, staff_id, base_score_bp, final_score_bp)
VALUES (:'tenant', :'proposal', :'order_id', :'staff', 8000, 8500);

INSERT INTO pii_vault.staff_reveal_authorizations (
    tenant_id, authorization_id, staff_id, proposal_id, purpose_code, kind, expires_at
) VALUES (:'tenant', :'authorization', :'staff', :'proposal', 'candidate_offer_call', 'candidate_consent',
          clock_timestamp() + interval '1 hour');

INSERT INTO pii_vault.pii_access_audit_ledger
    (tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code, revealed_at)
SELECT tenant, actor, 'Operator', staff, proposal, 'candidate_offer_call', clock_timestamp() - interval '1 minute'
FROM pii_race_cases CROSS JOIN generate_series(1, 14);
COMMIT;

CREATE FUNCTION pg_temp.verify_pii_reveal_race(
    dsn text, tenant uuid, actor uuid, branch uuid, staff uuid, proposal uuid, commit_first boolean
) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    worker text;
    first_pid integer;
    second_pid integer;
    quota integer;
    deadline timestamptz;
    reveal_query text := format(
        'SELECT remaining_15m_quota FROM pii_vault.reveal_staff_contact(%L, %L, %L)',
        staff, proposal, 'candidate_offer_call');
BEGIN
    FOREACH worker IN ARRAY ARRAY['pii_first', 'pii_second'] LOOP
        PERFORM dblink_connect(worker, dsn);
        PERFORM dblink_exec(worker, 'BEGIN ISOLATION LEVEL READ COMMITTED');
        PERFORM dblink_exec(worker, 'SET LOCAL statement_timeout = ''15s''');
        PERFORM dblink_exec(worker, 'SET LOCAL ROLE staffmatch_pii_race_fixture');
        PERFORM dblink_exec(worker, format('SET LOCAL app.current_tenant_id = %L', tenant));
        PERFORM dblink_exec(worker, format('SET LOCAL app.user_id = %L', actor));
        PERFORM dblink_exec(worker, format('SET LOCAL app.branch_id = %L', branch));
        PERFORM dblink_exec(worker, 'SET LOCAL app."current_role" = ''Operator''');
    END LOOP;
    SELECT pid INTO STRICT first_pid
    FROM dblink('pii_first', 'SELECT pg_backend_pid()') AS r(pid integer);
    SELECT pid INTO STRICT second_pid
    FROM dblink('pii_second', 'SELECT pg_backend_pid()') AS r(pid integer);

    SELECT balance INTO STRICT quota FROM dblink('pii_first', reveal_query) AS r(balance integer);
    IF quota IS DISTINCT FROM 0 THEN
        RAISE EXCEPTION 'First caller did not consume exactly the final short-window slot';
    END IF;
    IF dblink_send_query('pii_second', reveal_query) <> 1 THEN
        RAISE EXCEPTION 'Could not submit the second reveal request';
    END IF;

    deadline := clock_timestamp() + interval '5 seconds';
    LOOP
        EXIT WHEN first_pid = ANY(pg_blocking_pids(second_pid)) AND EXISTS (
            SELECT 1 FROM pg_locks WHERE pid = second_pid AND locktype = 'advisory' AND NOT granted
        );
        IF clock_timestamp() >= deadline OR dblink_is_busy('pii_second') = 0 THEN
            RAISE EXCEPTION 'Second caller did not wait on the first caller''s advisory lock';
        END IF;
        PERFORM pg_sleep(0.02);
    END LOOP;

    IF commit_first THEN
        PERFORM dblink_exec('pii_first', 'COMMIT');
        BEGIN
            PERFORM balance FROM dblink_get_result('pii_second') AS r(balance integer);
            RAISE EXCEPTION 'Second caller was not denied after the first caller committed';
        EXCEPTION WHEN SQLSTATE '54000' THEN
            IF SQLERRM <> 'PII_RATE_LIMIT_EXCEEDED: Reveal quota exceeded' THEN
                RAISE;
            END IF;
        END;
    ELSE
        PERFORM dblink_exec('pii_first', 'ROLLBACK');
        SELECT balance INTO STRICT quota FROM dblink_get_result('pii_second') AS r(balance integer);
        IF quota IS DISTINCT FROM 0 THEN
            RAISE EXCEPTION 'Second caller did not consume the final slot after rollback';
        END IF;
        PERFORM balance FROM dblink_get_result('pii_second') AS r(balance integer);
        PERFORM dblink_exec('pii_second', 'COMMIT');
    END IF;

    PERFORM dblink_disconnect('pii_second');
    PERFORM dblink_disconnect('pii_first');
END;
$$;

SELECT pg_temp.verify_pii_reveal_race(:'fixture_dsn', tenant, actor, :'branch', staff, proposal, commit_first)
FROM pii_race_cases;

DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM pii_race_cases c
        CROSS JOIN LATERAL (
            SELECT count(*) AS total, count(*) FILTER (WHERE a.authorization_id = c.authorization) AS authorized
            FROM pii_vault.pii_access_audit_ledger a
            WHERE a.tenant_id = c.tenant AND a.operator_id = c.actor
              AND a.staff_id = c.staff AND a.proposal_id = c.proposal AND a.purpose_code = 'candidate_offer_call'
        ) ledger
        WHERE ledger.total <> 15 OR ledger.authorized <> 1
    ) THEN
        RAISE EXCEPTION 'Each two-session case must commit exactly one scoped audit row';
    END IF;
END;
$$;

BEGIN;
DELETE FROM pii_vault.pii_access_audit_ledger a USING pii_race_cases c
WHERE a.tenant_id = c.tenant AND a.operator_id = c.actor;
DELETE FROM pii_vault.staff_reveal_authorizations WHERE tenant_id = :'tenant' AND authorization_id = :'authorization';
DELETE FROM matching_core.match_proposals WHERE tenant_id = :'tenant' AND proposal_id = :'proposal';
DELETE FROM saas_control.tenant_user_roles r USING pii_race_cases c
WHERE r.tenant_id = c.tenant AND r.user_id = c.actor;
DROP OWNED BY staffmatch_pii_race_fixture;
DROP ROLE staffmatch_pii_race_fixture;
DROP EXTENSION dblink;
COMMIT;

\echo [PASS] PII concurrent reveals respect the last slot after both commit and rollback.
