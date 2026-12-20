BEGIN;

CREATE TABLE matching_core.candidate_evaluations (
    tenant_id uuid NOT NULL,
    snapshot_id uuid NOT NULL,
    verdict text COLLATE "C" NOT NULL CHECK (verdict IN ('ACCEPT', 'MODIFY', 'REJECT')),
    reason_code text COLLATE "C" NOT NULL CHECK (
        reason_code IN ('SKILL_FIT', 'COMMUTE', 'COMPENSATION', 'AVAILABILITY', 'VERIFIED_REQUIREMENTS')
    ),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, snapshot_id),
    FOREIGN KEY (tenant_id, snapshot_id)
        REFERENCES matching_core.candidate_score_snapshots(tenant_id, snapshot_id) ON DELETE CASCADE
);

ALTER TABLE matching_core.candidate_evaluations ENABLE ROW LEVEL SECURITY;
ALTER TABLE matching_core.candidate_evaluations FORCE ROW LEVEL SECURITY;
CREATE POLICY candidate_evaluation_tenant ON matching_core.candidate_evaluations
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);
REVOKE ALL ON matching_core.candidate_evaluations FROM PUBLIC;

CREATE FUNCTION matching_core.reject_candidate_evaluation_rewrite()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    RAISE EXCEPTION 'A recorded candidate evaluation cannot be rewritten' USING ERRCODE = '23514';
END;
$$;
CREATE TRIGGER reject_candidate_evaluation_rewrite
    BEFORE UPDATE ON matching_core.candidate_evaluations
    FOR EACH ROW EXECUTE FUNCTION matching_core.reject_candidate_evaluation_rewrite();
CREATE TRIGGER reject_candidate_evaluation_truncate
    BEFORE TRUNCATE ON matching_core.candidate_evaluations
    FOR EACH STATEMENT EXECUTE FUNCTION matching_core.reject_candidate_evaluation_rewrite();
ALTER TABLE matching_core.candidate_evaluations ENABLE ALWAYS TRIGGER reject_candidate_evaluation_rewrite;
ALTER TABLE matching_core.candidate_evaluations ENABLE ALWAYS TRIGGER reject_candidate_evaluation_truncate;

-- A signed BFF principal sets the transaction-local scope. This entry point
-- neither changes the snapshot nor updates scores, weights, proposals or placements.
CREATE FUNCTION matching_core.record_candidate_evaluation(
    p_tenant uuid, p_snapshot uuid, p_operator uuid, p_generation bigint, p_stamp text,
    p_verdict text, p_reason text
)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp SET row_security = on SET TimeZone = 'UTC' AS $$
DECLARE
    evaluation matching_core.candidate_evaluations%ROWTYPE;
    signed_role text := CASE current_setting('app.current_role', true) COLLATE "C"
        WHEN 'Operator' THEN 'tenant_operator'
        WHEN 'BranchManager' THEN 'tenant_branch_manager'
    END;
BEGIN
    IF current_setting('transaction_isolation') NOT IN ('repeatable read', 'serializable') THEN
        RAISE EXCEPTION 'Candidate evaluation requires a stable database snapshot' USING ERRCODE = '55000';
    END IF;
    IF (p_verdict COLLATE "C" IN ('ACCEPT', 'MODIFY', 'REJECT')
       AND p_reason COLLATE "C" IN ('SKILL_FIT', 'COMMUTE', 'COMPENSATION', 'AVAILABILITY', 'VERIFIED_REQUIREMENTS')) IS NOT TRUE THEN
        RAISE EXCEPTION 'Invalid candidate evaluation decision' USING ERRCODE = '22023';
    END IF;
    IF p_tenant IS DISTINCT FROM NULLIF(current_setting('app.current_tenant_id', true), '')::uuid
       OR p_operator IS DISTINCT FROM NULLIF(current_setting('app.user_id', true), '')::uuid
       OR signed_role IS NULL OR NOT saas_control.lock_routed_placement(p_tenant, p_generation, p_stamp) THEN
        RAISE EXCEPTION 'Candidate evaluation snapshot is unavailable' USING ERRCODE = 'P0002';
    END IF;
    PERFORM FROM matching_core.candidate_score_snapshots s
    JOIN matching_core.job_orders o USING (tenant_id, order_id, branch_id)
    JOIN matching_core.staff_profiles p USING (tenant_id, staff_id, branch_id)
    JOIN saas_control.tenants t USING (tenant_id)
    JOIN saas_control.tenant_user_roles r ON r.tenant_id = s.tenant_id AND r.user_id = s.operator_id
    WHERE s.tenant_id = p_tenant AND s.snapshot_id = p_snapshot AND s.operator_id = p_operator
      AND t.status = 'active' AND r.is_active AND r.role_code = signed_role
      AND s.branch_id = ANY(r.assigned_branch_ids);
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Candidate evaluation snapshot is unavailable' USING ERRCODE = 'P0002';
    END IF;

    SELECT * INTO evaluation FROM matching_core.candidate_evaluations
    WHERE tenant_id = p_tenant AND snapshot_id = p_snapshot;
    IF FOUND THEN
        IF evaluation.verdict <> p_verdict OR evaluation.reason_code <> p_reason THEN
            RAISE EXCEPTION 'Snapshot already has a different evaluation' USING ERRCODE = '23505';
        END IF;
    ELSE
        INSERT INTO matching_core.candidate_evaluations (tenant_id, snapshot_id, verdict, reason_code)
        VALUES (p_tenant, p_snapshot, p_verdict, p_reason)
        ON CONFLICT (tenant_id, snapshot_id) DO NOTHING RETURNING * INTO evaluation;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Retry candidate evaluation after a concurrent insert' USING ERRCODE = '40001';
        END IF;
    END IF;

    RETURN jsonb_build_object('snapshot_id', evaluation.snapshot_id, 'verdict', evaluation.verdict,
        'reason_code', evaluation.reason_code, 'recorded_at', evaluation.recorded_at);
END;
$$;

REVOKE ALL ON FUNCTION matching_core.reject_candidate_evaluation_rewrite(),
    matching_core.record_candidate_evaluation(uuid, uuid, uuid, bigint, text, text, text) FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (
        SELECT FROM pg_class c CROSS JOIN LATERAL aclexplode(c.relacl) acl
        WHERE c.oid = 'matching_core.candidate_evaluations'::regclass AND acl.grantee <> c.relowner
        UNION ALL
        SELECT FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) acl
        WHERE p.oid IN ('matching_core.reject_candidate_evaluation_rewrite()'::regprocedure,
                        'matching_core.record_candidate_evaluation(uuid,uuid,uuid,bigint,text,text,text)'::regprocedure)
          AND acl.grantee <> p.proowner
    ) THEN
        RAISE EXCEPTION 'Default ACL exposes private candidate evaluation storage' USING ERRCODE = '55000';
    END IF;
END;
$$;

COMMIT;
