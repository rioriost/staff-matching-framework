BEGIN;

CREATE OR REPLACE FUNCTION matching_core.approve_ai_staging(
    p_kind TEXT,
    p_tenant UUID,
    p_source UUID,
    p_revision BIGINT,
    p_reviewed_json JSONB,
    p_reviewed_embedding DOUBLE PRECISION[],
    p_confidence DOUBLE PRECISION,
    p_approval TEXT
)
RETURNS void
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog
AS $$
BEGIN
    IF p_kind IS NULL OR p_kind NOT IN ('job_order', 'staff')
        OR p_tenant IS NULL OR p_source IS NULL OR p_revision IS NULL
        OR pg_catalog.jsonb_typeof(p_reviewed_json) IS DISTINCT FROM 'object'
        OR p_reviewed_embedding IS NULL
        OR p_confidence IS NULL OR p_confidence NOT BETWEEN 0.85 AND 1.0
        OR p_approval IS NULL OR p_approval NOT IN ('auto_approved', 'human_approved') THEN
        RAISE EXCEPTION 'Invalid AI staging review' USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- Lock the source before the staging row; KEY SHARE would allow non-key edits.
    IF p_kind = 'job_order' THEN
        IF p_reviewed_json->'contains_discriminatory_terms' IS DISTINCT FROM 'false'::jsonb THEN
            RAISE EXCEPTION 'A job review requires a negative discrimination flag'
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        PERFORM 1 FROM matching_core.job_orders AS o
         WHERE o.tenant_id = p_tenant AND o.order_id = p_source AND o.revision = p_revision
           FOR SHARE OF o;
    ELSE
        PERFORM 1 FROM matching_core.staff_profiles AS p
         WHERE p.tenant_id = p_tenant AND p.staff_id = p_source AND p.revision = p_revision
           FOR SHARE OF p;
    END IF;

    IF FOUND THEN
        IF p_kind = 'job_order' THEN
            UPDATE matching_core.job_order_ai_staging AS s
               SET schema_valid = true, confidence_score = p_confidence,
                   gate_status = p_approval, validated_at = pg_catalog.clock_timestamp()
             WHERE s.tenant_id = p_tenant AND s.order_id = p_source AND s.source_revision = p_revision
               AND s.extracted_json = p_reviewed_json AND s.embedding_vec = p_reviewed_embedding
               AND (s.gate_status <> 'quarantined' OR p_approval = 'human_approved');
        ELSE
            UPDATE matching_core.staff_ai_staging AS s
               SET schema_valid = true, confidence_score = p_confidence,
                   gate_status = p_approval, validated_at = pg_catalog.clock_timestamp()
             WHERE s.tenant_id = p_tenant AND s.staff_id = p_source AND s.source_revision = p_revision
               AND s.extracted_json = p_reviewed_json AND s.embedding_vec = p_reviewed_embedding
               AND (s.gate_status <> 'quarantined' OR p_approval = 'human_approved');
        END IF;
    END IF;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'AI staging review does not match a current, eligible artifact'
            USING ERRCODE = 'no_data_found';
    END IF;
END;
$$;

COMMIT;
