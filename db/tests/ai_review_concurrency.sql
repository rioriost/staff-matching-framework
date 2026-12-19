-- This test commits synthetic fixtures. Run only against a disposable migrated and seeded database.
\set fixture_dsn ''
\getenv fixture_dsn TEST_DATABASE_URL
SELECT length(:'fixture_dsn') > 0 AS fixture_dsn_set \gset
\if :fixture_dsn_set
\else
DO $$ BEGIN RAISE EXCEPTION 'TEST_DATABASE_URL must name the disposable fixture database'; END $$;
\endif

BEGIN;
CREATE EXTENSION dblink;
CREATE TEMP TABLE ai_review_cases AS
SELECT kind, scenario, '11111111-1111-1111-1111-111111111111'::uuid AS tenant,
       gen_random_uuid() AS source_id,
       CASE WHEN kind = 'job_order' THEN '{"contains_discriminatory_terms":false}'::jsonb ELSE '{}'::jsonb END AS payload
FROM (VALUES ('job_order'), ('staff')) AS kinds(kind)
CROSS JOIN (VALUES ('edit_commit'), ('edit_rollback'), ('review_commit')) AS scenarios(scenario);

INSERT INTO matching_core.job_orders (
    tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title, work_station_cd, occupation_cd,
    min_pay_rate, max_pay_rate, bill_rate, start_date, end_date, contract_days
)
SELECT tenant, source_id, source_id, source_id, source_id, 'AI-TEST', 'Fixture', 'ST-TOKYO', 'ISCO-2512',
       1500, 1600, 2000, current_date, current_date + 31, 32
FROM ai_review_cases WHERE kind = 'job_order';
INSERT INTO matching_core.staff_profiles (
    tenant_id, staff_id, branch_id, display_code, masked_name, nearest_station_cd, desired_min_wage
)
SELECT tenant, source_id, source_id, 'AI-TEST', 'Fixture', 'ST-TOKYO', 1500
FROM ai_review_cases WHERE kind = 'staff';
INSERT INTO matching_core.job_order_ai_staging (tenant_id, order_id, source_revision, extracted_json, embedding_vec)
SELECT tenant, source_id, 1, payload, ARRAY[1.0] FROM ai_review_cases WHERE kind = 'job_order';
INSERT INTO matching_core.staff_ai_staging (tenant_id, staff_id, source_revision, extracted_json, embedding_vec)
SELECT tenant, source_id, 1, payload, ARRAY[1.0] FROM ai_review_cases WHERE kind = 'staff';
COMMIT;

CREATE FUNCTION pg_temp.verify_ai_review_races(dsn text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    c record;
    source_edit text;
    review text;
    first_pid integer;
    second_pid integer;
    result text;
    deadline timestamptz;
BEGIN
    FOR c IN SELECT * FROM ai_review_cases ORDER BY kind, scenario LOOP
        source_edit := format('UPDATE matching_core.%I SET %I = ''Revised'' WHERE tenant_id = %L AND %I = %L',
            CASE c.kind WHEN 'job_order' THEN 'job_orders' ELSE 'staff_profiles' END,
            CASE c.kind WHEN 'job_order' THEN 'title' ELSE 'masked_name' END, c.tenant,
            CASE c.kind WHEN 'job_order' THEN 'order_id' ELSE 'staff_id' END, c.source_id);
        review := format(
            'SELECT ''approved'' FROM matching_core.approve_ai_staging(%L, %L, %L, 1, %L, ARRAY[1.0], 0.95, ''human_approved'')',
            c.kind, c.tenant, c.source_id, c.payload);

        PERFORM dblink_connect('ai_first', dsn);
        PERFORM dblink_connect('ai_second', dsn);
        PERFORM dblink_exec('ai_first', 'SET statement_timeout = ''15s''');
        PERFORM dblink_exec('ai_second', 'SET statement_timeout = ''15s''');
        PERFORM dblink_exec('ai_second', 'SET default_transaction_isolation = ''read committed''');
        SELECT pid INTO STRICT first_pid FROM dblink('ai_first', 'SELECT pg_backend_pid()') AS r(pid integer);
        SELECT pid INTO STRICT second_pid FROM dblink('ai_second', 'SELECT pg_backend_pid()') AS r(pid integer);

        PERFORM dblink_exec('ai_first', 'BEGIN ISOLATION LEVEL READ COMMITTED');
        IF c.scenario = 'review_commit' THEN
            SELECT value INTO STRICT result FROM dblink('ai_first', review) AS r(value text);
            IF result <> 'approved' OR dblink_send_query('ai_second', source_edit) <> 1 THEN
                RAISE EXCEPTION 'Could not run review followed by source edit (%)', c.kind;
            END IF;
        ELSE
            IF dblink_exec('ai_first', source_edit) <> 'UPDATE 1'
                OR dblink_send_query('ai_second', review) <> 1 THEN
                RAISE EXCEPTION 'Could not run source edit followed by review (%)', c.kind;
            END IF;
        END IF;

        deadline := clock_timestamp() + interval '5 seconds';
        LOOP
            EXIT WHEN first_pid = ANY(pg_blocking_pids(second_pid));
            IF dblink_is_busy('ai_second') = 0 THEN
                SELECT value INTO STRICT result FROM dblink_get_result('ai_second') AS r(value text);
                RAISE EXCEPTION 'Second transaction finished before the first (% / %): %', c.kind, c.scenario, result;
            END IF;
            IF clock_timestamp() >= deadline THEN
                RAISE EXCEPTION 'Second transaction did not wait for the first (% / %)', c.kind, c.scenario;
            END IF;
            PERFORM pg_sleep(0.02);
        END LOOP;

        PERFORM dblink_exec('ai_first', CASE c.scenario WHEN 'edit_rollback' THEN 'ROLLBACK' ELSE 'COMMIT' END);
        BEGIN
            SELECT value INTO STRICT result FROM dblink_get_result('ai_second') AS r(value text);
            IF c.scenario = 'edit_commit' OR result IS DISTINCT FROM
                (CASE c.scenario WHEN 'review_commit' THEN 'UPDATE 1' ELSE 'approved' END) THEN
                RAISE EXCEPTION 'Unexpected outcome (% / %): %', c.kind, c.scenario, result;
            END IF;
        EXCEPTION WHEN no_data_found THEN
            IF c.scenario <> 'edit_commit' OR SQLERRM <> 'AI staging review does not match a current, eligible artifact' THEN
                RAISE;
            END IF;
        END;
        PERFORM dblink_disconnect('ai_second');
        PERFORM dblink_disconnect('ai_first');
    END LOOP;
END;
$$;

SELECT pg_temp.verify_ai_review_races(:'fixture_dsn');

DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM ai_review_cases c
        LEFT JOIN matching_core.job_orders j ON c.kind = 'job_order' AND (j.tenant_id, j.order_id) = (c.tenant, c.source_id)
        LEFT JOIN matching_core.staff_profiles p ON c.kind = 'staff' AND (p.tenant_id, p.staff_id) = (c.tenant, c.source_id)
        LEFT JOIN matching_core.job_order_ai_staging js ON (js.tenant_id, js.order_id, js.source_revision) = (j.tenant_id, j.order_id, 1)
        LEFT JOIN matching_core.staff_ai_staging ps ON (ps.tenant_id, ps.staff_id, ps.source_revision) = (p.tenant_id, p.staff_id, 1)
        LEFT JOIN matching_core.v_published_job_order_ai jp ON (jp.tenant_id, jp.order_id) = (j.tenant_id, j.order_id)
        LEFT JOIN matching_core.v_published_staff_ai pp ON (pp.tenant_id, pp.staff_id) = (p.tenant_id, p.staff_id)
        WHERE COALESCE(j.revision, p.revision) IS DISTINCT FROM (CASE c.scenario WHEN 'edit_rollback' THEN 1 ELSE 2 END)
           OR COALESCE(js.gate_status, ps.gate_status) IS DISTINCT FROM
               (CASE c.scenario WHEN 'edit_commit' THEN 'pending' ELSE 'human_approved' END)
           OR (COALESCE(jp.source_revision, pp.source_revision) IS NOT NULL) IS DISTINCT FROM (c.scenario = 'edit_rollback')
    ) THEN
        RAISE EXCEPTION 'Unexpected committed source revision, approval or publication';
    END IF;
END;
$$;

BEGIN;
DELETE FROM matching_core.job_orders j USING ai_review_cases c
WHERE c.kind = 'job_order' AND (j.tenant_id, j.order_id) = (c.tenant, c.source_id);
DELETE FROM matching_core.staff_profiles p USING ai_review_cases c
WHERE c.kind = 'staff' AND (p.tenant_id, p.staff_id) = (c.tenant, c.source_id);
DROP EXTENSION dblink;
COMMIT;

\echo [PASS] Job and staff approvals serialize with source edits, including rollback.
