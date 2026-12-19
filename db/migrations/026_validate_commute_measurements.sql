BEGIN;

-- Validate existing rows as well as future writes. Correct any rows reported by
-- these constraints before retrying the migration; do not silently change route data.
ALTER TABLE industry_master.m_station_travel_matrix
    ADD CONSTRAINT station_travel_minutes_nonnegative CHECK (travel_minutes >= 0),
    ADD CONSTRAINT station_transfer_count_nonnegative CHECK (transfer_count >= 0);

ALTER TABLE matching_core.staff_profiles
    ADD CONSTRAINT staff_station_walk_minutes_nonnegative CHECK (station_walk_minutes >= 0);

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
           -- The guard keeps an inlined caller from casting a rejected total.
           CASE WHEN route.minutes <= sp.max_commute_minutes THEN route.minutes::SMALLINT END,
           tm.transfer_count, o.revision, sp.revision, o.search_query_text, sp.resume_search_text
    FROM matching_core.job_orders o
    JOIN industry_master.m_mhlw_occupations occupation ON occupation.occupation_cd = o.occupation_cd
    JOIN matching_core.staff_profiles sp
      ON sp.tenant_id = o.tenant_id AND sp.branch_id = p_branch_id
     AND sp.availability_status = 'available' AND sp.available_from <= o.start_date
    JOIN industry_master.m_station_travel_matrix tm
      ON tm.from_station_cd = sp.nearest_station_cd AND tm.to_station_cd = o.work_station_cd
    CROSS JOIN LATERAL (
        SELECT tm.travel_minutes::INTEGER + sp.station_walk_minutes::INTEGER AS minutes
    ) route
    WHERE o.tenant_id = p_tenant_id AND o.branch_id = p_branch_id
      AND o.order_id = ANY(p_order_ids) AND o.status = 'open'
      AND route.minutes <= sp.max_commute_minutes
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
            AND NOT EXISTS (
                SELECT 1
                FROM contract_finance.staff_indefinite_employment_verifications v
                WHERE v.tenant_id = t.tenant_id AND v.branch_id = o.branch_id
                  AND v.staff_id = t.staff_id AND v.org_unit_id = t.org_unit_id
                  AND v.workplace_id = t.workplace_id AND v.workplace_id = o.workplace_id
                  -- Counting and scoring use the same allocation transaction time.
                  AND v.revoked_at IS NULL AND v.verified_at <= transaction_timestamp()
                  AND v.valid_from <= LEAST(o.start_date, (transaction_timestamp() AT TIME ZONE 'Asia/Tokyo')::date)
                  AND v.expires_on > GREATEST(o.end_date, (transaction_timestamp() AT TIME ZONE 'Asia/Tokyo')::date)
            )
      )
$$;

COMMIT;
