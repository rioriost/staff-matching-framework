BEGIN;

CREATE TYPE matching_core.dispatch_pair AS (
    order_id uuid,
    staff_id uuid,
    commute_minutes smallint,
    transfer_count smallint
);

CREATE FUNCTION matching_core.eval_age_graph_compatibility(p_req_quals text[], p_staff_quals text[])
RETURNS double precision
LANGUAGE plpgsql IMMUTABLE
AS $$
DECLARE
    v_total integer := COALESCE(array_length(p_req_quals, 1), 0);
    v_matched integer := 0;
    q text;
BEGIN
    IF v_total = 0 THEN
        RETURN 0.88;
    END IF;
    FOREACH q IN ARRAY p_req_quals LOOP
        IF q = ANY(COALESCE(p_staff_quals, '{}')) THEN
            v_matched := v_matched + 1;
        END IF;
    END LOOP;
    RETURN GREATEST(0.15, LEAST(1.0, v_matched::double precision / v_total::double precision));
END;
$$;

CREATE OR REPLACE FUNCTION matching_core.eval_age_graph_compatibility(
    p_tenant_id uuid, p_staff_id uuid, p_order_id uuid
)
RETURNS double precision
LANGUAGE sql STABLE
AS $$
    SELECT matching_core.eval_age_graph_compatibility(
        (SELECT required_qual_codes FROM matching_core.job_orders
         WHERE tenant_id = p_tenant_id AND order_id = p_order_id),
        (SELECT verified_qual_codes FROM matching_core.staff_profiles
         WHERE tenant_id = p_tenant_id AND staff_id = p_staff_id)
    )
$$;

-- Internal invoker scorer. Prepared pairs come from the same statement snapshot.
CREATE FUNCTION matching_core.score_dispatch_candidates(
    p_tenant_id uuid, p_branch_id uuid, p_order_ids uuid[], p_top_k integer,
    p_pairs matching_core.dispatch_pair[]
)
RETURNS TABLE (
    order_id uuid, staff_id uuid, commute_minutes smallint, transfer_count smallint,
    hybrid_rrf_score double precision, graph_skill_compat_score double precision,
    published_feature_vec double precision[], score_bp bigint
)
LANGUAGE sql STABLE
AS $$
WITH pairs AS (
    SELECT order_id, staff_id, commute_minutes, transfer_count
    FROM matching_core.eligible_candidate_pairs(p_tenant_id, p_branch_id, p_order_ids)
    WHERE p_pairs IS NULL
    UNION ALL
    SELECT order_id, staff_id, commute_minutes, transfer_count FROM unnest(p_pairs)
),
eligible AS MATERIALIZED (
    SELECT e.order_id, e.staff_id, e.commute_minutes, e.transfer_count,
           o.revision AS job_revision, sp.revision AS staff_revision,
           o.search_query_text, sp.resume_search_text, o.required_qual_codes, sp.verified_qual_codes
    FROM pairs e
    JOIN matching_core.job_orders o ON o.tenant_id = p_tenant_id AND o.order_id = e.order_id
    JOIN matching_core.staff_profiles sp ON sp.tenant_id = p_tenant_id AND sp.staff_id = e.staff_id
),
job_vectors AS MATERIALIZED (
    SELECT ai.order_id, ai.job_embedding, matching_core.valid_embedding_norm(ai.job_embedding) AS norm
    FROM matching_core.v_published_job_order_ai ai
    JOIN (SELECT DISTINCT order_id, job_revision FROM eligible) h
      ON ai.order_id = h.order_id AND ai.source_revision = h.job_revision
    WHERE ai.tenant_id = p_tenant_id
),
staff_vectors AS MATERIALIZED (
    SELECT ai.staff_id, ai.skill_embedding, matching_core.valid_embedding_norm(ai.skill_embedding) AS norm
    FROM matching_core.v_published_staff_ai ai
    JOIN (SELECT DISTINCT staff_id, staff_revision FROM eligible) h
      ON ai.staff_id = h.staff_id AND ai.source_revision = h.staff_revision
    WHERE ai.tenant_id = p_tenant_id
),
scored AS MATERIALIZED (
    SELECT h.order_id, h.staff_id, h.commute_minutes, h.transfer_count,
           CASE WHEN sv.norm IS NOT NULL AND jv.norm IS NOT NULL
                     AND cardinality(sv.skill_embedding) = cardinality(jv.job_embedding)
                THEN (
                    SELECT GREATEST(0.0, LEAST(1.0, sum(x * y) / (sv.norm * jv.norm)))
                    FROM unnest(sv.skill_embedding, jv.job_embedding) AS components(x, y)
                )
                ELSE 0.5
           END AS vec_sim,
           matching_core.bm25_lexical_score(h.resume_search_text, h.search_query_text) AS bm25_sim,
           matching_core.eval_age_graph_compatibility(h.required_qual_codes, h.verified_qual_codes) AS graph_compat
    FROM eligible h
    LEFT JOIN job_vectors jv ON jv.order_id = h.order_id
    LEFT JOIN staff_vectors sv ON sv.staff_id = h.staff_id
),
ranked_by_order AS (
    SELECT h.*,
           (1.0 / (60 + RANK() OVER (PARTITION BY h.order_id ORDER BY h.vec_sim DESC NULLS LAST))) +
           (1.0 / (60 + RANK() OVER (PARTITION BY h.order_id ORDER BY h.bm25_sim DESC))) AS rrf_score
    FROM scored h
)
SELECT r.order_id, r.staff_id, r.commute_minutes, r.transfer_count, r.rrf_score, r.graph_compat,
       ARRAY[
           r.vec_sim,
           r.bm25_sim,
           r.graph_compat,
           GREATEST(0.0, 1.0 - (r.commute_minutes::float8 / 90.0)),
           GREATEST(0.0, 1.0 - (r.transfer_count::float8 / 4.0))
       ],
       round((r.rrf_score * 30 * 0.7 + r.graph_compat * 0.3) * 10000)::bigint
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

CREATE OR REPLACE FUNCTION matching_core.fetch_eligible_candidate_edges(
    p_tenant_id uuid, p_branch_id uuid, p_operator_id uuid, p_order_ids uuid[],
    p_top_k integer DEFAULT 50
)
RETURNS TABLE (
    order_id uuid, staff_id uuid, commute_minutes smallint, transfer_count smallint,
    hybrid_rrf_score double precision, graph_skill_compat_score double precision,
    published_feature_vec double precision[]
)
LANGUAGE sql STABLE
AS $$
    SELECT e.order_id, e.staff_id, e.commute_minutes, e.transfer_count, e.hybrid_rrf_score,
           e.graph_skill_compat_score, e.published_feature_vec
    FROM matching_core.score_dispatch_candidates(
        p_tenant_id, p_branch_id, p_order_ids, p_top_k, NULL
    ) e
$$;

CREATE OR REPLACE FUNCTION matching_core.verified_dispatch_edges(
    p_tenant_id uuid, p_branch_id uuid, p_operator_id uuid, p_order_ids uuid[]
)
RETURNS TABLE (order_id uuid, staff_id uuid, score_bp bigint)
LANGUAGE sql STABLE
AS $$
    -- Keep the legal preflight from being inlined into the per-row eligibility filter.
    WITH preflight AS MATERIALIZED (
        SELECT matching_core.verified_dispatch_order_ids(p_tenant_id, p_branch_id, p_order_ids) AS order_ids
    )
    SELECT e.order_id, e.staff_id, e.score_bp
    FROM preflight v
    CROSS JOIN LATERAL matching_core.score_dispatch_candidates(
        p_tenant_id, p_branch_id, v.order_ids, 2147483647, NULL
    ) e
$$;

CREATE FUNCTION matching_core.bounded_dispatch_edges(p_tenant_id uuid, p_order_ids uuid[])
RETURNS TABLE (eligible_count bigint, order_id uuid, staff_id uuid, score_bp bigint)
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    pairs matching_core.dispatch_pair[];
BEGIN
    -- Keep only fixed-width inputs so the bounded graph does not copy resume text.
    WITH verified AS MATERIALIZED (
        SELECT o.branch_id, matching_core.verified_dispatch_order_ids(
            p_tenant_id, o.branch_id, array_agg(o.order_id)
        ) AS order_ids
        FROM matching_core.job_orders o
        WHERE o.tenant_id = p_tenant_id AND o.order_id = ANY(p_order_ids)
        GROUP BY o.branch_id
    )
    SELECT array_agg(ROW(p.order_id, p.staff_id, p.commute_minutes, p.transfer_count)::matching_core.dispatch_pair)
    INTO pairs
    FROM (
        SELECT e.order_id, e.staff_id, e.commute_minutes, e.transfer_count
        FROM verified v
        CROSS JOIN LATERAL matching_core.eligible_candidate_pairs(p_tenant_id, v.branch_id, v.order_ids) e
        LIMIT 25001
    ) p;

    eligible_count := COALESCE(cardinality(pairs), 0);
    IF eligible_count = 0 OR eligible_count > 25000 THEN
        RETURN NEXT;
        RETURN;
    END IF;

    RETURN QUERY
    SELECT eligible_count, e.order_id, e.staff_id, e.score_bp
    FROM matching_core.score_dispatch_candidates(p_tenant_id, NULL, NULL, 2147483647, pairs) e;
END;
$$;

REVOKE ALL ON FUNCTION matching_core.score_dispatch_candidates(uuid, uuid, uuid[], integer, matching_core.dispatch_pair[]),
    matching_core.bounded_dispatch_edges(uuid, uuid[]) FROM PUBLIC;
-- Existing fenced runtimes can still use the legacy scoring wrappers during rollout.
GRANT EXECUTE ON FUNCTION matching_core.score_dispatch_candidates(uuid, uuid, uuid[], integer, matching_core.dispatch_pair[])
    TO staffmatch_fenced_runtime;

COMMIT;
