BEGIN;

CREATE FUNCTION matching_core.dispatch_eligible_branch_pairs(p_tenant_id UUID, p_branch_id UUID)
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
    WHERE o.tenant_id = p_tenant_id AND o.branch_id = p_branch_id AND o.status = 'open'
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

REVOKE ALL ON FUNCTION matching_core.dispatch_eligible_branch_pairs(uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION matching_core.dispatch_eligible_branch_pairs(uuid, uuid) TO staffmatch_fenced_runtime;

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
    WITH requested AS MATERIALIZED (
        SELECT o.order_id, o.required_qual_codes
        FROM matching_core.job_orders o
        WHERE o.tenant_id = p_tenant_id AND o.branch_id = p_branch_id
          AND o.order_id = ANY(p_order_ids) AND o.status = 'open'
    ),
    staff_keys AS MATERIALIZED (
        SELECT DISTINCT s.staff_id, q.code
        FROM matching_core.staff_profiles s
        CROSS JOIN LATERAL unnest(s.verified_qual_codes) q(code)
        WHERE cardinality(p_order_ids) > 1
          AND EXISTS (SELECT FROM requested WHERE cardinality(required_qual_codes) > 0)
          AND s.tenant_id = p_tenant_id AND s.branch_id = p_branch_id
          AND s.availability_status = 'available' AND q.code IS NOT NULL
    ),
    key_counts AS MATERIALIZED (
        SELECT code, count(*) AS staff_count FROM staff_keys GROUP BY code
    ),
    job_keys AS MATERIALIZED (
        SELECT r.order_id, k.code
        FROM requested r
        CROSS JOIN LATERAL (
            -- Every required code is necessary; prefer the one shared by the fewest staff.
            SELECT requirement.code
            FROM unnest(r.required_qual_codes) requirement(code)
            LEFT JOIN key_counts c USING (code)
            ORDER BY c.staff_count NULLS FIRST, requirement.code NULLS FIRST
            LIMIT 1
        ) k
        WHERE cardinality(p_order_ids) > 1
    ),
    shortlisted AS (
        SELECT j.order_id, k.staff_id
        FROM job_keys j JOIN staff_keys k USING (code)
        UNION ALL
        SELECT r.order_id, s.staff_id
        FROM requested r
        CROSS JOIN matching_core.staff_profiles s
        WHERE cardinality(r.required_qual_codes) = 0
          AND s.tenant_id = p_tenant_id AND s.branch_id = p_branch_id
          AND s.availability_status = 'available'
    )
    SELECT e.* FROM matching_core.dispatch_eligible_branch_pairs(p_tenant_id, p_branch_id) e
    WHERE cardinality(p_order_ids) <= 1 AND e.order_id = ANY(p_order_ids)
    UNION ALL
    SELECT e.*
    FROM shortlisted pair
    JOIN matching_core.dispatch_eligible_branch_pairs(p_tenant_id, p_branch_id) e USING (order_id, staff_id)
    WHERE cardinality(p_order_ids) > 1
$$;

COMMIT;
