BEGIN;
-- Do not let the upgrade check silently skip tenants.
SET LOCAL row_security = off;

ALTER TABLE matching_core.job_order_ai_staging
    ADD CONSTRAINT job_order_ai_staging_source_fk
    FOREIGN KEY (tenant_id, order_id) REFERENCES matching_core.job_orders (tenant_id, order_id) ON DELETE CASCADE;

ALTER TABLE matching_core.staff_ai_staging
    ADD CONSTRAINT staff_ai_staging_source_fk
    FOREIGN KEY (tenant_id, staff_id) REFERENCES matching_core.staff_profiles (tenant_id, staff_id) ON DELETE CASCADE;

DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM matching_core.job_order_ai_staging s
        JOIN matching_core.job_orders o USING (tenant_id, order_id)
        WHERE s.source_revision > o.revision
    ) OR EXISTS (
        SELECT 1 FROM matching_core.staff_ai_staging s
        JOIN matching_core.staff_profiles p USING (tenant_id, staff_id)
        WHERE s.source_revision > p.revision
    ) THEN
        RAISE EXCEPTION 'AI staging contains a source revision that has not occurred'
            USING ERRCODE = 'check_violation';
    END IF;
END;
$$;

CREATE FUNCTION matching_core.validate_ai_staging_source()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $$
DECLARE
    is_job BOOLEAN := TG_RELID = 'matching_core.job_order_ai_staging'::regclass;
    source_changed BOOLEAN;
    current_revision BIGINT;
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF is_job THEN
            source_changed := NEW.order_id <> OLD.order_id;
        ELSE
            source_changed := NEW.staff_id <> OLD.staff_id;
        END IF;
        IF source_changed OR NEW.tenant_id <> OLD.tenant_id OR NEW.source_revision <> OLD.source_revision THEN
            RAISE EXCEPTION 'A staged artifact cannot change its source identity or revision'
                USING ERRCODE = 'check_violation';
        END IF;
        RETURN NULL;
    END IF;

    IF is_job THEN
        SELECT revision INTO current_revision
          FROM matching_core.job_orders
         WHERE tenant_id = NEW.tenant_id AND order_id = NEW.order_id;
    ELSE
        SELECT revision INTO current_revision
          FROM matching_core.staff_profiles
         WHERE tenant_id = NEW.tenant_id AND staff_id = NEW.staff_id;
    END IF;
    IF current_revision IS NULL THEN
        RAISE EXCEPTION 'A staged artifact requires a source in its tenant'
            USING ERRCODE = 'foreign_key_violation';
    END IF;
    IF current_revision <> NEW.source_revision THEN
        RAISE EXCEPTION 'A staged artifact must reference the current source revision'
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER validate_ai_staging_source
    AFTER INSERT OR UPDATE OF tenant_id, order_id, source_revision ON matching_core.job_order_ai_staging
    FOR EACH ROW EXECUTE FUNCTION matching_core.validate_ai_staging_source();

CREATE TRIGGER validate_ai_staging_source
    AFTER INSERT OR UPDATE OF tenant_id, staff_id, source_revision ON matching_core.staff_ai_staging
    FOR EACH ROW EXECUTE FUNCTION matching_core.validate_ai_staging_source();

COMMIT;
