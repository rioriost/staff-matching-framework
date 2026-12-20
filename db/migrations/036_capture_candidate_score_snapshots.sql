BEGIN;

CREATE TABLE matching_core.candidate_score_snapshots (
    tenant_id uuid NOT NULL REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    snapshot_id uuid NOT NULL,
    branch_id uuid NOT NULL,
    order_id uuid NOT NULL,
    order_revision bigint NOT NULL CHECK (order_revision > 0),
    staff_id uuid NOT NULL,
    staff_revision bigint NOT NULL CHECK (staff_revision > 0),
    operator_id uuid NOT NULL,
    model_version text NOT NULL CHECK (model_version = 'dispatch-rrf-graph-v1'),
    score_bp bigint NOT NULL CHECK (score_bp BETWEEN 0 AND 10000),
    -- These are dispatch scoring observations, not the five demo learning axes.
    observations double precision[] NOT NULL CHECK ((
        array_dims(observations) = '[1:5]'
        AND observations[1] BETWEEN 0.0 AND 1.0
        AND observations[2] >= 0.0 AND observations[2] < 'Infinity'::double precision
        AND observations[3] BETWEEN 0.0 AND 1.0
        AND observations[4] BETWEEN 0.0 AND 1.0
        AND observations[5] BETWEEN 0.0 AND 1.0
    ) IS TRUE),
    hybrid_rrf_score double precision NOT NULL CHECK (hybrid_rrf_score BETWEEN 0.0 AND 1.0),
    captured_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, snapshot_id)
);

ALTER TABLE matching_core.candidate_score_snapshots ENABLE ROW LEVEL SECURITY;
ALTER TABLE matching_core.candidate_score_snapshots FORCE ROW LEVEL SECURITY;
CREATE POLICY candidate_snapshot_tenant ON matching_core.candidate_score_snapshots
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);
REVOKE ALL ON matching_core.candidate_score_snapshots FROM PUBLIC;

CREATE FUNCTION matching_core.reject_candidate_snapshot_rewrite()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    RAISE EXCEPTION 'A candidate scoring snapshot cannot be rewritten' USING ERRCODE = '23514';
END;
$$;
CREATE TRIGGER reject_candidate_snapshot_rewrite
    BEFORE UPDATE ON matching_core.candidate_score_snapshots
    FOR EACH ROW EXECUTE FUNCTION matching_core.reject_candidate_snapshot_rewrite();
CREATE TRIGGER reject_candidate_snapshot_truncate
    BEFORE TRUNCATE ON matching_core.candidate_score_snapshots
    FOR EACH STATEMENT EXECUTE FUNCTION matching_core.reject_candidate_snapshot_rewrite();
ALTER TABLE matching_core.candidate_score_snapshots ENABLE ALWAYS TRIGGER reject_candidate_snapshot_rewrite;
ALTER TABLE matching_core.candidate_score_snapshots ENABLE ALWAYS TRIGGER reject_candidate_snapshot_truncate;

-- Internal capture only. A snapshot is not an allocation, proposal publication, or PII authorization.
CREATE FUNCTION matching_core.capture_candidate_score_snapshot(
    p_tenant uuid, p_snapshot uuid, p_order uuid, p_staff uuid,
    p_operator uuid, p_generation bigint, p_stamp text
)
RETURNS void LANGUAGE plpgsql VOLATILE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    candidate record;
    admitted bigint;
    scored record;
    existing matching_core.candidate_score_snapshots%ROWTYPE;
BEGIN
    IF current_setting('transaction_isolation') NOT IN ('repeatable read', 'serializable') THEN
        RAISE EXCEPTION 'Candidate capture requires a stable database snapshot' USING ERRCODE = '55000';
    END IF;
    IF p_snapshot IS NULL OR p_tenant IS DISTINCT FROM NULLIF(current_setting('app.current_tenant_id', true), '')::uuid
       OR NOT saas_control.lock_routed_placement(p_tenant, p_generation, p_stamp) THEN
        RAISE EXCEPTION 'Candidate capture requires a snapshot key and the current tenant Stamp' USING ERRCODE = '55000';
    END IF;

    SELECT o.branch_id, o.revision AS order_revision, s.revision AS staff_revision
    INTO candidate
    FROM matching_core.job_orders o
    JOIN matching_core.staff_profiles s USING (tenant_id, branch_id)
    JOIN saas_control.tenants t USING (tenant_id)
    WHERE o.tenant_id = p_tenant AND o.order_id = p_order AND s.staff_id = p_staff
      AND o.status = 'open' AND t.status = 'active'
      AND EXISTS (
          SELECT FROM saas_control.tenant_user_roles r
          WHERE r.tenant_id = p_tenant AND r.user_id = p_operator AND r.is_active
            AND r.role_code IN ('tenant_operator', 'tenant_branch_manager')
            AND o.branch_id = ANY(r.assigned_branch_ids)
      );
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No current candidate pair in the operator branch' USING ERRCODE = '55000';
    END IF;

    SELECT * INTO existing FROM matching_core.candidate_score_snapshots
    WHERE tenant_id = p_tenant AND snapshot_id = p_snapshot;
    IF FOUND THEN
        IF existing.operator_id = p_operator AND existing.branch_id = candidate.branch_id
           AND existing.order_id = p_order AND existing.staff_id = p_staff THEN
            RETURN;
        END IF;
        RAISE EXCEPTION 'Snapshot key already belongs to a different candidate or operator' USING ERRCODE = '55000';
    END IF;

    SELECT count(*) INTO admitted
    FROM (
        SELECT FROM matching_core.eligible_candidate_pairs(p_tenant, candidate.branch_id,
            matching_core.verified_dispatch_order_ids(p_tenant, candidate.branch_id, ARRAY[p_order]))
        LIMIT 25001
    ) AS bounded;
    IF admitted = 0 OR admitted > 25000 THEN
        RAISE EXCEPTION 'Candidate snapshot cannot score this candidate population' USING ERRCODE = '55000';
    END IF;

    SELECT edges.score_bp, features.hybrid_rrf_score, features.published_feature_vec
    INTO scored
    FROM matching_core.verified_dispatch_edges(p_tenant, candidate.branch_id, p_operator, ARRAY[p_order]) edges
    JOIN matching_core.fetch_eligible_candidate_edges(p_tenant, candidate.branch_id, p_operator,
        ARRAY[p_order], 2147483647) features USING (order_id, staff_id)
    WHERE edges.order_id = p_order AND edges.staff_id = p_staff;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Candidate is not eligible for verified dispatch scoring' USING ERRCODE = '55000';
    END IF;

    INSERT INTO matching_core.candidate_score_snapshots (
        tenant_id, snapshot_id, branch_id, order_id, order_revision, staff_id, staff_revision,
        operator_id, model_version, score_bp, observations, hybrid_rrf_score
    ) VALUES (
        p_tenant, p_snapshot, candidate.branch_id, p_order, candidate.order_revision,
        p_staff, candidate.staff_revision, p_operator, 'dispatch-rrf-graph-v1',
        scored.score_bp, scored.published_feature_vec, scored.hybrid_rrf_score
    ) ON CONFLICT (tenant_id, snapshot_id) DO NOTHING;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Retry candidate capture after a concurrent insert' USING ERRCODE = '40001';
    END IF;
END;
$$;

REVOKE ALL ON FUNCTION matching_core.reject_candidate_snapshot_rewrite(),
    matching_core.capture_candidate_score_snapshot(uuid, uuid, uuid, uuid, uuid, bigint, text) FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (
        SELECT FROM pg_class c CROSS JOIN LATERAL aclexplode(c.relacl) acl
        WHERE c.oid = 'matching_core.candidate_score_snapshots'::regclass AND acl.grantee <> c.relowner
        UNION ALL
        SELECT FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) acl
        WHERE p.oid IN ('matching_core.reject_candidate_snapshot_rewrite()'::regprocedure,
                        'matching_core.capture_candidate_score_snapshot(uuid,uuid,uuid,uuid,uuid,bigint,text)'::regprocedure)
          AND acl.grantee <> p.proowner
    ) THEN
        RAISE EXCEPTION 'Default ACL exposes private candidate snapshot storage' USING ERRCODE = '55000';
    END IF;
END;
$$;

COMMIT;
