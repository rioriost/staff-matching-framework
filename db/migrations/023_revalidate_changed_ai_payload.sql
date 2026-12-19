BEGIN;

CREATE FUNCTION matching_core.reset_edited_ai_validation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $$
BEGIN
    NEW.schema_valid := FALSE;
    NEW.confidence_score := 0.0;
    NEW.gate_status := CASE
        WHEN OLD.gate_status = 'quarantined' OR NEW.gate_status = 'quarantined' THEN 'quarantined'
        ELSE 'pending'
    END;
    RETURN NEW;
END;
$$;

CREATE TRIGGER reset_edited_ai_validation
    BEFORE UPDATE OF extracted_json, embedding_vec ON matching_core.job_order_ai_staging
    FOR EACH ROW
    WHEN (OLD.extracted_json IS DISTINCT FROM NEW.extracted_json
          OR OLD.embedding_vec IS DISTINCT FROM NEW.embedding_vec)
    EXECUTE FUNCTION matching_core.reset_edited_ai_validation();

CREATE TRIGGER reset_edited_ai_validation
    BEFORE UPDATE OF extracted_json, embedding_vec ON matching_core.staff_ai_staging
    FOR EACH ROW
    WHEN (OLD.extracted_json IS DISTINCT FROM NEW.extracted_json
          OR OLD.embedding_vec IS DISTINCT FROM NEW.embedding_vec)
    EXECUTE FUNCTION matching_core.reset_edited_ai_validation();

COMMIT;
