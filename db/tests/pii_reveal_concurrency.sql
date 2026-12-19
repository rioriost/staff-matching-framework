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

CREATE TEMP TABLE pii_audit_race_cases AS
SELECT commit_first, gen_random_uuid() AS first_actor, gen_random_uuid() AS second_actor
FROM (VALUES (true), (false)) AS scenarios(commit_first);

INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids)
SELECT tenant, actor, actor, 'tenant_operator', ARRAY[:'branch']::uuid[] FROM pii_race_cases
UNION ALL
SELECT :'tenant'::uuid, actor.id, actor.id, 'tenant_operator', ARRAY[:'branch']::uuid[]
FROM pii_audit_race_cases CROSS JOIN LATERAL (VALUES (first_actor), (second_actor)) AS actor(id);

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
        EXIT WHEN first_pid = ANY(pg_blocking_pids(second_pid));
        IF clock_timestamp() >= deadline OR dblink_is_busy('pii_second') = 0 THEN
            RAISE EXCEPTION 'Second caller did not wait on the first caller''s transaction';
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

CREATE FUNCTION pg_temp.verify_pii_audit_append_race(
    dsn text, tenant uuid, first_actor uuid, second_actor uuid, branch uuid, staff uuid, proposal uuid,
    commit_first boolean
) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    worker text;
    first_pid integer;
    second_pid integer;
    quota integer;
    deadline timestamptz;
    before_tip pii_vault.pii_access_audit_ledger%ROWTYPE;
    other_tenant uuid := gen_random_uuid();
    other_genesis boolean;
    appended_actors uuid[];
    expected_actors uuid[] := CASE WHEN commit_first THEN ARRAY[first_actor, second_actor, second_actor]
                                   ELSE ARRAY[second_actor] END;
    linked boolean;
    reveal_query text := format(
        'SELECT remaining_15m_quota FROM pii_vault.reveal_staff_contact(%L, %L, %L)',
        staff, proposal, 'candidate_offer_call');
BEGIN
    SELECT a.* INTO STRICT before_tip FROM pii_vault.pii_access_audit_ledger a WHERE a.tenant_id = tenant
    ORDER BY a.chain_sequence DESC LIMIT 1;
    IF commit_first THEN
        PERFORM dblink_connect('audit_stale', dsn);
        PERFORM dblink_exec('audit_stale', 'BEGIN ISOLATION LEVEL REPEATABLE READ');
        PERFORM dblink_exec('audit_stale', 'SET LOCAL statement_timeout = ''15s''');
        PERFORM sequence FROM dblink('audit_stale', format(
            'SELECT max(chain_sequence) FROM pii_vault.pii_access_audit_ledger WHERE tenant_id = %L', tenant
        )) AS r(sequence bigint);
    END IF;
    FOREACH worker IN ARRAY ARRAY['audit_first', 'audit_second'] LOOP
        PERFORM dblink_connect(worker, dsn);
        PERFORM dblink_exec(worker, 'BEGIN ISOLATION LEVEL READ COMMITTED');
        PERFORM dblink_exec(worker, 'SET LOCAL statement_timeout = ''15s''');
        PERFORM dblink_exec(worker, 'SET LOCAL ROLE staffmatch_pii_race_fixture');
        PERFORM dblink_exec(worker, format('SET LOCAL app.current_tenant_id = %L', tenant));
        PERFORM dblink_exec(worker, format('SET LOCAL app.user_id = %L',
            CASE WHEN worker = 'audit_first' THEN first_actor ELSE second_actor END));
        PERFORM dblink_exec(worker, format('SET LOCAL app.branch_id = %L', branch));
        PERFORM dblink_exec(worker, 'SET LOCAL app."current_role" = ''Operator''');
    END LOOP;
    SELECT pid INTO STRICT first_pid
    FROM dblink('audit_first', 'SELECT pg_backend_pid()') AS r(pid integer);
    SELECT pid INTO STRICT second_pid
    FROM dblink('audit_second', 'SELECT pg_backend_pid()') AS r(pid integer);
    SELECT balance INTO STRICT quota FROM dblink('audit_first', reveal_query) AS r(balance integer);
    IF quota IS DISTINCT FROM 14 OR dblink_send_query('audit_second', reveal_query) <> 1 THEN
        RAISE EXCEPTION 'Failed to start the independent audit appends';
    END IF;

    deadline := clock_timestamp() + interval '5 seconds';
    LOOP
        EXIT WHEN first_pid = ANY(pg_blocking_pids(second_pid));
        IF clock_timestamp() >= deadline OR dblink_is_busy('audit_second') = 0 THEN
            RAISE EXCEPTION 'Different actors did not serialize on the same tenant chain';
        END IF;
        PERFORM pg_sleep(0.02);
    END LOOP;

    IF commit_first THEN
        -- A different tenant's legacy append must proceed while this chain is locked.
        PERFORM set_config('lock_timeout', '2s', true);
        INSERT INTO pii_vault.pii_access_audit_ledger
            (tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code)
        VALUES (other_tenant, first_actor, 'Operator', staff, proposal, 'candidate_offer_call')
        RETURNING chain_sequence = 1 AND previous_audit_id IS NULL INTO other_genesis;
        IF other_genesis IS DISTINCT FROM true THEN
            RAISE EXCEPTION 'Other tenant did not append its own genesis while the first tenant was locked';
        END IF;
        DELETE FROM pii_vault.pii_access_audit_ledger WHERE tenant_id = other_tenant;
        DELETE FROM pii_vault.pii_audit_chain_serializers WHERE tenant_id = other_tenant;

        -- A waiter for the chain must not hold the second actor's quota lock.
        PERFORM dblink_exec('audit_first', format('SET LOCAL app.user_id = %L', second_actor));
        SELECT balance INTO STRICT quota FROM dblink('audit_first', reveal_query) AS r(balance integer);
        IF quota IS DISTINCT FROM 14 THEN
            RAISE EXCEPTION 'The first transaction could not append for a second actor before releasing the chain';
        END IF;
        PERFORM dblink_exec('audit_first', 'COMMIT');
    ELSE
        PERFORM dblink_exec('audit_first', 'ROLLBACK');
    END IF;
    SELECT balance INTO STRICT quota FROM dblink_get_result('audit_second') AS r(balance integer);
    IF quota IS DISTINCT FROM (CASE WHEN commit_first THEN 13 ELSE 14 END) THEN
        RAISE EXCEPTION 'Independent actor did not see the expected committed quota history';
    END IF;
    PERFORM balance FROM dblink_get_result('audit_second') AS r(balance integer);
    PERFORM dblink_exec('audit_second', 'COMMIT');
    PERFORM dblink_disconnect('audit_first');
    PERFORM dblink_disconnect('audit_second');

    IF commit_first THEN
        BEGIN
            PERFORM dblink_exec('audit_stale', format(
                'INSERT INTO pii_vault.pii_access_audit_ledger
                    (tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code)
                 VALUES (%L, %L, ''Operator'', %L, %L, ''candidate_offer_call'')',
                tenant, first_actor, staff, proposal));
            RAISE EXCEPTION 'A legacy append tried to reuse a stale chain snapshot';
        EXCEPTION WHEN serialization_failure THEN
            NULL;
        END;
        PERFORM dblink_exec('audit_stale', 'ROLLBACK');
        PERFORM dblink_disconnect('audit_stale');
    END IF;

    SELECT array_agg(operator_id ORDER BY chain_sequence),
           bool_and(chain_sequence = before_tip.chain_sequence + ordinal AND previous_audit_id = expected_previous)
    INTO appended_actors, linked
    FROM (
        SELECT a.*, row_number() OVER (ORDER BY a.chain_sequence) AS ordinal,
               lag(a.audit_id, 1, before_tip.audit_id) OVER (ORDER BY a.chain_sequence) AS expected_previous
        FROM pii_vault.pii_access_audit_ledger a
        WHERE a.tenant_id = tenant AND a.chain_sequence > before_tip.chain_sequence
    ) AS appends;
    IF appended_actors IS DISTINCT FROM expected_actors OR linked IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'Concurrent appends did not form a gap-free suffix linked to the committed tip';
    END IF;
END;
$$;

SELECT pg_temp.verify_pii_audit_append_race(
    :'fixture_dsn', :'tenant', first_actor, second_actor, :'branch', :'staff', :'proposal', commit_first
)
FROM pii_audit_race_cases ORDER BY commit_first DESC;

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
DELETE FROM pii_vault.pii_access_audit_ledger a
WHERE a.tenant_id = :'tenant' AND a.proposal_id = :'proposal';
DELETE FROM pii_vault.staff_reveal_authorizations WHERE tenant_id = :'tenant' AND authorization_id = :'authorization';
DELETE FROM matching_core.match_proposals WHERE tenant_id = :'tenant' AND proposal_id = :'proposal';
DELETE FROM saas_control.tenant_user_roles r
WHERE r.tenant_id = :'tenant' AND r.user_id IN (
    SELECT actor FROM pii_race_cases
    UNION ALL SELECT first_actor FROM pii_audit_race_cases
    UNION ALL SELECT second_actor FROM pii_audit_race_cases
);
DROP OWNED BY staffmatch_pii_race_fixture;
DROP ROLE staffmatch_pii_race_fixture;
DROP EXTENSION dblink;
COMMIT;

\echo [PASS] PII concurrent reveals respect the last slot after both commit and rollback.
\echo [PASS] PII appends serialize across actors, roll back cleanly, isolate tenants, and reject stale snapshots.
