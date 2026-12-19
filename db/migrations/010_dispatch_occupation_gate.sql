CREATE OR REPLACE FUNCTION matching_core.verified_dispatch_order_ids(
    p_tenant_id UUID, p_branch_id UUID, p_order_ids UUID[]
)
RETURNS UUID[]
LANGUAGE sql STABLE
AS $$
    SELECT array_agg(o.order_id)
    FROM matching_core.job_orders o
    JOIN industry_master.m_mhlw_occupations occupation ON occupation.occupation_cd = o.occupation_cd
    JOIN contract_finance.client_workplaces w
      ON w.tenant_id = o.tenant_id AND w.workplace_id = o.workplace_id
     AND w.client_company_id = o.client_id
    JOIN industry_master.m_jis_municipalities m ON m.municipality_cd = w.municipality_cd
    JOIN industry_master.m_jis_prefectures p ON p.pref_cd = m.pref_cd
    WHERE o.tenant_id = p_tenant_id AND o.branch_id = p_branch_id
      AND o.order_id = ANY(p_order_ids) AND o.dispatch_permitted IS TRUE
      AND occupation.is_dispatch_prohibited IS FALSE
      AND o.minimum_shift_rest_hours >= 11 AND o.end_date < w.office_conflict_date
      AND p.min_wage_effective_date <= o.start_date
      AND p.current_min_hourly_wage > 0 AND o.min_pay_rate >= p.current_min_hourly_wage
$$;
