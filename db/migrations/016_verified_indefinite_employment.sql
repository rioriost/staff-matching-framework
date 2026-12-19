BEGIN;

CREATE TABLE IF NOT EXISTS contract_finance.staff_indefinite_employment_verifications (
    tenant_id UUID NOT NULL,
    branch_id UUID NOT NULL,
    staff_id UUID NOT NULL,
    workplace_id UUID NOT NULL,
    org_unit_id UUID NOT NULL,
    evidence_id UUID NOT NULL,
    verified_at TIMESTAMPTZ NOT NULL DEFAULT transaction_timestamp(),
    valid_from DATE NOT NULL,
    expires_on DATE NOT NULL,
    revoked_at TIMESTAMPTZ,
    PRIMARY KEY (tenant_id, branch_id, staff_id, org_unit_id, workplace_id),
    FOREIGN KEY (tenant_id, staff_id, org_unit_id)
        REFERENCES contract_finance.staff_org_unit_tenures (tenant_id, staff_id, org_unit_id) ON DELETE CASCADE,
    FOREIGN KEY (tenant_id, staff_id)
        REFERENCES matching_core.staff_profiles (tenant_id, staff_id) ON DELETE CASCADE,
    CHECK (isfinite(valid_from) AND isfinite(expires_on) AND valid_from < expires_on),
    CHECK (isfinite(verified_at) AND (revoked_at IS NULL OR (isfinite(revoked_at) AND revoked_at >= verified_at)))
);

COMMENT ON TABLE contract_finance.staff_indefinite_employment_verifications IS
    'Owner-managed attestations of independently verified indefinite employment for one branch and tenure. Do not populate from the legacy flag, employment_type, or a dispatch document URI.';
COMMENT ON COLUMN contract_finance.staff_indefinite_employment_verifications.evidence_id IS
    'Opaque reference to the authoritative employment evidence checked by the trusted writer; not exposed to runtime.';
COMMENT ON COLUMN contract_finance.staff_indefinite_employment_verifications.expires_on IS
    'First unverified day in Japan; verification must be current and cover the entire proposed dispatch.';

REVOKE ALL ON TABLE contract_finance.staff_indefinite_employment_verifications FROM PUBLIC;
ALTER TABLE contract_finance.staff_indefinite_employment_verifications ENABLE ROW LEVEL SECURITY;
ALTER TABLE contract_finance.staff_indefinite_employment_verifications FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rls_indefinite_employment_verifications ON contract_finance.staff_indefinite_employment_verifications;
-- Allocation passes each branch as a SQL argument rather than setting a single session branch.
CREATE POLICY rls_indefinite_employment_verifications ON contract_finance.staff_indefinite_employment_verifications
    USING (
        tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid
        AND EXISTS (
            SELECT 1 FROM saas_control.tenant_user_roles r
            WHERE r.tenant_id = staff_indefinite_employment_verifications.tenant_id
              AND r.user_id = NULLIF(current_setting('app.user_id', true), '')::uuid
              AND r.is_active AND staff_indefinite_employment_verifications.branch_id = ANY(r.assigned_branch_ids)
        )
    );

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
    WHERE o.tenant_id = p_tenant_id AND o.branch_id = p_branch_id
      AND o.order_id = ANY(p_order_ids) AND o.status = 'open'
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
