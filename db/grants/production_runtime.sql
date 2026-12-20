-- Run as the database owner after migrations with psql -v runtime_role=<login role>.
-- The runtime role must be a non-owner, non-superuser role without BYPASSRLS.
-- Only existing disposable, direct-SQL diagnostic fixtures may opt out.
\if :{?production_runtime_fixture_unfenced}
\else
\set production_runtime_fixture_unfenced false
\endif
\if :production_runtime_fixture_unfenced
\else
DO $$
BEGIN
    IF to_regprocedure('saas_control.lock_routed_placement(uuid,bigint,text)') IS NULL THEN
        RAISE EXCEPTION 'Apply migration 031 in this database before granting production runtime access';
    END IF;
END;
$$;
GRANT staffmatch_fenced_runtime TO :"runtime_role" WITH INHERIT TRUE, SET FALSE;
REVOKE SELECT ON saas_control.tenant_placements FROM :"runtime_role";
\endif
GRANT USAGE ON SCHEMA saas_control, industry_master, matching_core, contract_finance TO :"runtime_role";
GRANT SELECT (tenant_id, status) ON saas_control.tenants TO :"runtime_role";
GRANT SELECT ON saas_control.tenant_user_roles TO :"runtime_role";
GRANT SELECT ON industry_master.m_jis_prefectures, industry_master.m_jis_municipalities,
    industry_master.m_station_travel_matrix, industry_master.m_mhlw_occupations TO :"runtime_role";
GRANT SELECT ON matching_core.job_orders, matching_core.staff_profiles,
    matching_core.job_order_ai_staging, matching_core.staff_ai_staging,
    matching_core.v_published_job_order_ai, matching_core.v_published_staff_ai TO :"runtime_role";
GRANT SELECT ON contract_finance.client_workplaces, contract_finance.staff_org_unit_tenures TO :"runtime_role";
GRANT EXECUTE ON FUNCTION matching_core.verified_dispatch_edges(uuid, uuid, uuid, uuid[]),
    matching_core.verified_dispatch_order_ids(uuid, uuid, uuid[]),
    matching_core.eligible_candidate_pairs(uuid, uuid, uuid[]),
    matching_core.fetch_eligible_candidate_edges(uuid, uuid, uuid, uuid[], integer),
    matching_core.cosine_similarity_vec(double precision[], double precision[]),
    matching_core.bm25_lexical_score(text, text),
    matching_core.eval_age_graph_compatibility(uuid, uuid, uuid) TO :"runtime_role";

SELECT to_regprocedure('matching_core.valid_embedding_norm(double precision[])') IS NOT NULL AS has_embedding_norm \gset
\if :has_embedding_norm
GRANT EXECUTE ON FUNCTION matching_core.valid_embedding_norm(double precision[]) TO :"runtime_role";
\endif

SELECT to_regprocedure('matching_core.bounded_dispatch_edges(uuid,uuid[])') IS NOT NULL AS has_bounded_dispatch \gset
\if :has_bounded_dispatch
GRANT EXECUTE ON FUNCTION matching_core.bounded_dispatch_edges(uuid, uuid[]) TO :"runtime_role";
\endif

SELECT to_regclass('contract_finance.staff_indefinite_employment_verifications') IS NOT NULL AS has_indefinite_verifications \gset
\if :has_indefinite_verifications
GRANT SELECT (tenant_id, branch_id, staff_id, workplace_id, org_unit_id, verified_at, valid_from, expires_on, revoked_at)
    ON contract_finance.staff_indefinite_employment_verifications TO :"runtime_role";
\endif
