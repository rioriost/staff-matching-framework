-- Opt-in only, after migrations and production_runtime.sql.
-- Run as the database owner: psql -X -v runtime_role=<login role> -f db/grants/production_evaluations.sql
\set ON_ERROR_STOP on
SELECT EXISTS (
    SELECT FROM pg_catalog.pg_roles r
    WHERE r.rolname = :'runtime_role'
      AND r.rolcanlogin
      AND NOT (r.rolsuper OR r.rolbypassrls OR r.rolreplication OR r.rolcreaterole OR r.rolcreatedb)
      AND pg_has_role(r.oid, 'staffmatch_fenced_runtime'::regrole::oid, 'USAGE')
      AND NOT has_table_privilege(r.oid, 'matching_core.candidate_evaluations', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
      AND NOT has_table_privilege(r.oid, 'matching_core.candidate_score_snapshots', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
      AND NOT has_any_column_privilege(r.oid, 'matching_core.candidate_evaluations', 'SELECT,INSERT,UPDATE,REFERENCES')
      AND NOT has_any_column_privilege(r.oid, 'matching_core.candidate_score_snapshots', 'SELECT,INSERT,UPDATE,REFERENCES')
      AND NOT has_function_privilege(r.oid,
          'matching_core.capture_candidate_score_snapshot(uuid,uuid,uuid,uuid,uuid,bigint,text)', 'EXECUTE')
) AS production_evaluation_role_valid \gset
\if :production_evaluation_role_valid
GRANT EXECUTE ON FUNCTION matching_core.record_candidate_evaluation(uuid, uuid, uuid, bigint, text, text, text)
    TO :"runtime_role";
\else
DO $$
BEGIN
    RAISE EXCEPTION 'Candidate evaluation requires a restricted, fenced production role';
END;
$$;
\endif
\unset production_evaluation_role_valid
