BEGIN;

-- A role marker, not an application login or a source of table privileges.
DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = 'staffmatch_fenced_runtime') THEN
        CREATE ROLE staffmatch_fenced_runtime NOLOGIN NOSUPERUSER NOBYPASSRLS;
    ELSIF EXISTS (
        SELECT FROM pg_catalog.pg_roles r
        WHERE r.rolname = 'staffmatch_fenced_runtime'
          AND (r.rolcanlogin OR r.rolsuper OR r.rolbypassrls OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication
               OR EXISTS (SELECT FROM pg_catalog.pg_auth_members m WHERE m.member = r.oid))
    ) THEN
        RAISE EXCEPTION 'staffmatch_fenced_runtime must be an unprivileged role marker' USING ERRCODE = '55000';
    END IF;
END;
$$;

LOCK TABLE saas_control.tenant_placements IN SHARE ROW EXCLUSIVE MODE;

-- Retain the last issued generation even when a placement or tenant is deleted.
CREATE TABLE saas_control.placement_generation_history (
    tenant_id uuid PRIMARY KEY,
    last_generation bigint NOT NULL CHECK (last_generation >= 1)
);
REVOKE ALL ON saas_control.placement_generation_history FROM PUBLIC;
DO $$
BEGIN
    IF EXISTS (
        SELECT FROM pg_catalog.pg_class c
        CROSS JOIN LATERAL pg_catalog.aclexplode(c.relacl) acl
        WHERE c.oid = 'saas_control.placement_generation_history'::regclass AND acl.grantee <> c.relowner
    ) THEN
        RAISE EXCEPTION 'Default ACL exposes the private placement generation authority' USING ERRCODE = '55000';
    END IF;
END;
$$;
INSERT INTO saas_control.placement_generation_history (tenant_id, last_generation)
SELECT tenant_id, placement_generation FROM saas_control.tenant_placements;

CREATE FUNCTION saas_control.prepare_placement_generation()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF NEW.tenant_id IS DISTINCT FROM OLD.tenant_id OR NEW.placement_generation < OLD.placement_generation THEN
        RAISE EXCEPTION 'Placement tenant identity and generation cannot be reassigned or rolled back'
            USING ERRCODE = '23514';
    END IF;
    IF NEW.placement_generation = OLD.placement_generation
       AND (to_jsonb(NEW) - 'updated_at') IS DISTINCT FROM (to_jsonb(OLD) - 'updated_at') THEN
        NEW.placement_generation := OLD.placement_generation + 1;
    END IF;
    RETURN NEW;
END;
$$;

CREATE FUNCTION saas_control.record_placement_generation()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'UPDATE' AND NEW.placement_generation = OLD.placement_generation THEN
        RETURN NULL;
    END IF;
    INSERT INTO saas_control.placement_generation_history AS h (tenant_id, last_generation)
    VALUES (NEW.tenant_id, NEW.placement_generation)
    ON CONFLICT (tenant_id) DO UPDATE SET last_generation = EXCLUDED.last_generation
    WHERE h.last_generation < EXCLUDED.last_generation;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Placement generation was already issued' USING ERRCODE = '23514';
    END IF;
    RETURN NULL;
END;
$$;

CREATE FUNCTION saas_control.reject_placement_truncate()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    RAISE EXCEPTION 'Placement authority cannot be truncated' USING ERRCODE = '23514';
END;
$$;

REVOKE ALL ON FUNCTION saas_control.prepare_placement_generation(),
    saas_control.record_placement_generation(), saas_control.reject_placement_truncate() FROM PUBLIC;
CREATE TRIGGER prepare_placement_generation BEFORE UPDATE ON saas_control.tenant_placements
    FOR EACH ROW EXECUTE FUNCTION saas_control.prepare_placement_generation();
ALTER TABLE saas_control.tenant_placements ENABLE ALWAYS TRIGGER prepare_placement_generation;
CREATE TRIGGER record_placement_generation AFTER INSERT OR UPDATE ON saas_control.tenant_placements
    FOR EACH ROW EXECUTE FUNCTION saas_control.record_placement_generation();
ALTER TABLE saas_control.tenant_placements ENABLE ALWAYS TRIGGER record_placement_generation;
CREATE TRIGGER reject_placement_truncate BEFORE TRUNCATE ON saas_control.tenant_placements
    FOR EACH STATEMENT EXECUTE FUNCTION saas_control.reject_placement_truncate();
ALTER TABLE saas_control.tenant_placements ENABLE ALWAYS TRIGGER reject_placement_truncate;
CREATE TRIGGER reject_placement_truncate BEFORE TRUNCATE ON saas_control.placement_generation_history
    FOR EACH STATEMENT EXECUTE FUNCTION saas_control.reject_placement_truncate();
ALTER TABLE saas_control.placement_generation_history ENABLE ALWAYS TRIGGER reject_placement_truncate;

CREATE FUNCTION saas_control.lock_shared_placement(p_tenant_id uuid, p_generation bigint)
RETURNS boolean LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF p_tenant_id IS NULL OR p_generation IS NULL OR p_generation < 1 THEN
        RETURN false;
    END IF;
    -- FOR KEY SHARE would not conflict with a non-key placement update. At
    -- REPEATABLE READ a concurrent change to a matching snapshot row aborts
    -- the caller; at READ COMMITTED PostgreSQL rechecks the updated row.
    PERFORM 1 FROM saas_control.tenant_placements p
    WHERE p.tenant_id = p_tenant_id AND p.isolation_mode = 'shared_rls'
      AND p.placement_generation = p_generation
    FOR SHARE OF p;
    RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION saas_control.lock_shared_placement(uuid, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION saas_control.lock_shared_placement(uuid, bigint) TO staffmatch_fenced_runtime;

DO $$
DECLARE
    relation regclass;
BEGIN
    -- Shared tenant relations reachable by the production router and its
    -- invoker-security SQL helpers/views. Existing tenant RLS still applies.
    FOREACH relation IN ARRAY ARRAY[
        'matching_core.job_orders'::regclass,
        'matching_core.staff_profiles'::regclass,
        'matching_core.job_order_ai_staging'::regclass,
        'matching_core.staff_ai_staging'::regclass,
        'contract_finance.client_workplaces'::regclass,
        'contract_finance.staff_org_unit_tenures'::regclass,
        'contract_finance.staff_indefinite_employment_verifications'::regclass
    ] LOOP
        EXECUTE format($policy$
            CREATE POLICY shared_placement_generation ON %s AS RESTRICTIVE FOR ALL TO staffmatch_fenced_runtime
            USING ((SELECT saas_control.lock_shared_placement(
                NULLIF(pg_catalog.current_setting('app.current_tenant_id', true), '')::uuid,
                NULLIF(pg_catalog.current_setting('app.placement_generation', true), '')::bigint
            )))
        $policy$, relation);
    END LOOP;
END;
$$;

COMMIT;
