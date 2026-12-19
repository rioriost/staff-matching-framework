BEGIN;

CREATE FUNCTION matching_core.advance_ai_source_revision()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $$
BEGIN
    IF NEW.revision < OLD.revision THEN
        RAISE EXCEPTION 'Source revision must not decrease' USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.revision = OLD.revision AND NEW IS DISTINCT FROM OLD THEN
        NEW.revision := OLD.revision + 1;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER advance_ai_source_revision
    BEFORE UPDATE ON matching_core.job_orders
    FOR EACH ROW EXECUTE FUNCTION matching_core.advance_ai_source_revision();

CREATE TRIGGER advance_ai_source_revision
    BEFORE UPDATE ON matching_core.staff_profiles
    FOR EACH ROW EXECUTE FUNCTION matching_core.advance_ai_source_revision();

COMMIT;
