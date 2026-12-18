CREATE OR REPLACE FUNCTION matching_core.verified_dispatch_order_ids(
    p_tenant_id UUID, p_branch_id UUID, p_order_ids UUID[]
)
RETURNS UUID[]
LANGUAGE sql STABLE
AS $$
    SELECT array_agg(o.order_id)
    FROM matching_core.job_orders o
    JOIN contract_finance.client_workplaces w
      ON w.tenant_id = o.tenant_id AND w.workplace_id = o.workplace_id
     AND w.client_company_id = o.client_id
    JOIN industry_master.m_jis_municipalities m ON m.municipality_cd = w.municipality_cd
    JOIN industry_master.m_jis_prefectures p ON p.pref_cd = m.pref_cd
    WHERE o.tenant_id = p_tenant_id AND o.branch_id = p_branch_id
      AND o.order_id = ANY(p_order_ids) AND o.dispatch_permitted IS TRUE
      AND o.minimum_shift_rest_hours >= 11 AND o.end_date < w.office_conflict_date
      AND p.min_wage_effective_date <= o.start_date
      AND p.current_min_hourly_wage > 0 AND o.min_pay_rate >= p.current_min_hourly_wage
$$;

CREATE OR REPLACE FUNCTION matching_core.eligible_candidate_pairs(
    p_tenant_id UUID, p_branch_id UUID, p_order_ids UUID[]
)
RETURNS TABLE (
    order_id UUID,
    staff_id UUID,
    commute_minutes SMALLINT,
    transfer_count SMALLINT,
    job_revision BIGINT,
    staff_revision BIGINT,
    search_query_text TEXT,
    resume_search_text TEXT
)
LANGUAGE sql STABLE
AS $$
    SELECT o.order_id, sp.staff_id,
           (tm.travel_minutes + sp.station_walk_minutes)::SMALLINT, tm.transfer_count,
           o.revision, sp.revision, o.search_query_text, sp.resume_search_text
    FROM matching_core.job_orders o
    JOIN matching_core.staff_profiles sp
      ON sp.tenant_id = o.tenant_id AND sp.branch_id = p_branch_id
     AND sp.availability_status = 'available' AND sp.available_from <= o.start_date
    JOIN industry_master.m_station_travel_matrix tm
      ON tm.from_station_cd = sp.nearest_station_cd AND tm.to_station_cd = o.work_station_cd
     AND (tm.travel_minutes + sp.station_walk_minutes) <= sp.max_commute_minutes
    WHERE o.tenant_id = p_tenant_id AND o.order_id = ANY(p_order_ids) AND o.status = 'open'
      AND sp.desired_min_wage <= o.max_pay_rate
      AND sp.verified_qual_codes @> o.required_qual_codes
      AND NOT (o.client_id = ANY(sp.recent_1yr_direct_employer_ids))
      AND (o.contract_days >= 31 OR sp.day_dispatch_exception_eligible = TRUE)
      AND NOT EXISTS (
          SELECT 1
          FROM contract_finance.staff_org_unit_tenures t
          WHERE t.tenant_id = o.tenant_id
            AND t.staff_id = sp.staff_id
            AND t.org_unit_id = o.org_unit_id
            AND t.individual_conflict_date <= o.end_date
      )
$$;

CREATE OR REPLACE FUNCTION matching_core.fetch_eligible_candidate_edges(
    p_tenant_id UUID,
    p_branch_id UUID,
    p_operator_id UUID,
    p_order_ids UUID[],
    p_top_k INT DEFAULT 50
)
RETURNS TABLE (
    order_id UUID,
    staff_id UUID,
    commute_minutes SMALLINT,
    transfer_count SMALLINT,
    hybrid_rrf_score DOUBLE PRECISION,
    graph_skill_compat_score DOUBLE PRECISION,
    published_feature_vec DOUBLE PRECISION[]
)
LANGUAGE sql STABLE
AS $$
WITH scored AS (
    SELECT h.order_id, h.staff_id, h.commute_minutes, h.transfer_count,
           matching_core.cosine_similarity_vec(sp_ai.skill_embedding, o_ai.job_embedding) AS vec_sim,
           matching_core.bm25_lexical_score(h.resume_search_text, h.search_query_text) AS bm25_sim
    FROM matching_core.eligible_candidate_pairs(p_tenant_id, p_branch_id, p_order_ids) h
    LEFT JOIN matching_core.v_published_job_order_ai o_ai
      ON o_ai.tenant_id = p_tenant_id AND o_ai.order_id = h.order_id
     AND o_ai.source_revision = h.job_revision
    LEFT JOIN matching_core.v_published_staff_ai sp_ai
      ON sp_ai.tenant_id = p_tenant_id AND sp_ai.staff_id = h.staff_id
     AND sp_ai.source_revision = h.staff_revision
),
ranked_by_order AS (
    SELECT h.*,
           (1.0 / (60 + RANK() OVER (PARTITION BY h.order_id ORDER BY h.vec_sim DESC NULLS LAST))) +
           (1.0 / (60 + RANK() OVER (PARTITION BY h.order_id ORDER BY h.bm25_sim DESC))) AS rrf_score,
           matching_core.eval_age_graph_compatibility(p_tenant_id, h.staff_id, h.order_id) AS graph_compat
    FROM scored h
)
SELECT r.order_id, r.staff_id, r.commute_minutes, r.transfer_count, r.rrf_score, r.graph_compat,
       ARRAY[
           r.vec_sim,
           r.bm25_sim,
           r.graph_compat,
           GREATEST(0.0, 1.0 - (r.commute_minutes::float8 / 90.0)),
           GREATEST(0.0, 1.0 - (r.transfer_count::float8 / 4.0))
       ]
FROM (
    SELECT *,
           ROW_NUMBER() OVER (
               PARTITION BY order_id
               ORDER BY (rrf_score * 0.7 + graph_compat * 0.3) DESC
           ) AS rn
    FROM ranked_by_order
) r
WHERE r.rn <= p_top_k
$$;

CREATE OR REPLACE FUNCTION matching_core.verified_dispatch_edges(
    p_tenant_id UUID, p_branch_id UUID, p_operator_id UUID, p_order_ids UUID[]
)
RETURNS TABLE (order_id UUID, staff_id UUID, score_bp BIGINT)
LANGUAGE sql STABLE
AS $$
    SELECT e.order_id, e.staff_id,
           round((e.hybrid_rrf_score * 30 * 0.7 + e.graph_skill_compat_score * 0.3) * 10000)::bigint
    FROM matching_core.fetch_eligible_candidate_edges(
        p_tenant_id, p_branch_id, p_operator_id,
        matching_core.verified_dispatch_order_ids(p_tenant_id, p_branch_id, p_order_ids), 2147483647
    ) e
$$;
