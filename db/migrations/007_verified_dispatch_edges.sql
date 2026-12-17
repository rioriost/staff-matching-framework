-- Unverified orders must not enter production dispatch matching.
ALTER VIEW matching_core.v_published_job_order_ai SET (security_invoker = true);
ALTER VIEW matching_core.v_published_staff_ai SET (security_invoker = true);

ALTER TABLE matching_core.job_orders
    ADD COLUMN IF NOT EXISTS workplace_id UUID,
    ADD COLUMN IF NOT EXISTS dispatch_permitted BOOLEAN,
    ADD COLUMN IF NOT EXISTS minimum_shift_rest_hours SMALLINT;

CREATE OR REPLACE FUNCTION matching_core.verified_dispatch_edges(
    p_tenant_id UUID, p_branch_id UUID, p_operator_id UUID, p_order_ids UUID[]
)
RETURNS TABLE (order_id UUID, staff_id UUID, score_bp BIGINT)
LANGUAGE sql STABLE
AS $$
    WITH verified_orders AS (
        SELECT array_agg(o.order_id) AS ids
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
    )
    SELECT e.order_id, e.staff_id,
           round((e.hybrid_rrf_score * 30 * 0.7 + e.graph_skill_compat_score * 0.3) * 10000)::bigint
    FROM verified_orders v
    CROSS JOIN LATERAL matching_core.fetch_eligible_candidate_edges(
        p_tenant_id, p_branch_id, p_operator_id, v.ids, 2147483647
    ) e
$$;
