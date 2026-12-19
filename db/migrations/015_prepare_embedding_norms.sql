BEGIN;

CREATE OR REPLACE FUNCTION matching_core.valid_embedding_norm(embedding DOUBLE PRECISION[])
RETURNS DOUBLE PRECISION
LANGUAGE sql IMMUTABLE
AS $$
    SELECT CASE
        WHEN cardinality(embedding) BETWEEN 1 AND 4096
             AND array_ndims(embedding) = 1 AND array_lower(embedding, 1) = 1
        THEN (
            SELECT sqrt(NULLIF(sum(x * x), 0.0))
            FROM unnest(embedding) AS components(x)
            WHERE x = 0.0 OR abs(x) BETWEEN 1e-100::float8 AND 1.0::float8
            HAVING count(*) = cardinality(embedding)
        )
    END
$$;

REVOKE EXECUTE ON FUNCTION matching_core.valid_embedding_norm(DOUBLE PRECISION[]) FROM PUBLIC;

CREATE OR REPLACE FUNCTION matching_core.cosine_similarity_vec(
    a DOUBLE PRECISION[], b DOUBLE PRECISION[]
)
RETURNS DOUBLE PRECISION
LANGUAGE plpgsql IMMUTABLE
AS $$
DECLARE
    norm_a DOUBLE PRECISION;
    norm_b DOUBLE PRECISION;
BEGIN
    IF cardinality(a) IS DISTINCT FROM cardinality(b) THEN
        RETURN 0.5;
    END IF;
    norm_a := matching_core.valid_embedding_norm(a);
    norm_b := matching_core.valid_embedding_norm(b);
    IF norm_a IS NULL OR norm_b IS NULL THEN
        RETURN 0.5;
    END IF;
    RETURN (
        SELECT GREATEST(0.0, LEAST(1.0, sum(x * y) / (norm_a * norm_b)))
        FROM unnest(a, b) AS components(x, y)
    );
END;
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
WITH eligible AS MATERIALIZED (
    SELECT * FROM matching_core.eligible_candidate_pairs(p_tenant_id, p_branch_id, p_order_ids)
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
           matching_core.bm25_lexical_score(h.resume_search_text, h.search_query_text) AS bm25_sim
    FROM eligible h
    LEFT JOIN job_vectors jv ON jv.order_id = h.order_id
    LEFT JOIN staff_vectors sv ON sv.staff_id = h.staff_id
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

COMMIT;
