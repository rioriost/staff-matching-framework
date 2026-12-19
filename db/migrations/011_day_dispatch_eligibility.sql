BEGIN;

ALTER TABLE matching_core.staff_profiles
    ALTER COLUMN day_dispatch_exception_eligible SET DEFAULT FALSE,
    ADD COLUMN IF NOT EXISTS day_dispatch_exception_verified BOOLEAN NOT NULL DEFAULT FALSE;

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
    JOIN industry_master.m_mhlw_occupations occupation ON occupation.occupation_cd = o.occupation_cd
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
      AND CASE
          WHEN isfinite(o.start_date) AND isfinite(o.end_date)
               AND o.end_date >= o.start_date AND o.contract_days > 0
          THEN (o.contract_days >= 31 AND o.end_date - o.start_date >= 30)
               OR occupation.is_day_dispatch_exempt
               OR (sp.day_dispatch_exception_eligible AND sp.day_dispatch_exception_verified)
          ELSE FALSE
      END
      AND NOT EXISTS (
          SELECT 1
          FROM contract_finance.staff_org_unit_tenures t
          WHERE t.tenant_id = o.tenant_id
            AND t.staff_id = sp.staff_id
            AND t.org_unit_id = o.org_unit_id
            AND t.individual_conflict_date <= o.end_date
      )
$$;

COMMIT;
