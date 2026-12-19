BEGIN;

ALTER TABLE saas_control.stamp_cutover_authority ADD COLUMN dedicated_tenant_id uuid;

-- A stable lock target even when the authority singleton has not been configured.
-- Route decisions also depend on activation of plans for *other* tenants.
CREATE TABLE saas_control.stamp_routing_guard (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton)
);
INSERT INTO saas_control.stamp_routing_guard DEFAULT VALUES;
REVOKE ALL ON saas_control.stamp_routing_guard FROM PUBLIC;

CREATE FUNCTION saas_control.advance_stamp_routing_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    -- Force a new row version so pre-existing REPEATABLE READ snapshots cannot
    -- continue with a configuration they observed before this change.
    UPDATE saas_control.stamp_routing_guard SET singleton = true WHERE singleton;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Stamp routing authority guard is missing' USING ERRCODE = '55000';
    END IF;
    RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION saas_control.advance_stamp_routing_guard() FROM PUBLIC;

CREATE TRIGGER advance_stamp_routing_authority
AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON saas_control.stamp_cutover_authority
FOR EACH STATEMENT EXECUTE FUNCTION saas_control.advance_stamp_routing_guard();
ALTER TABLE saas_control.stamp_cutover_authority ENABLE ALWAYS TRIGGER advance_stamp_routing_authority;
CREATE TRIGGER advance_stamp_routing_activation
AFTER INSERT OR UPDATE OF phase ON saas_control.stamp_cutover_plans FOR EACH ROW
WHEN (NEW.phase = 'target-active')
EXECUTE FUNCTION saas_control.advance_stamp_routing_guard();
ALTER TABLE saas_control.stamp_cutover_plans ENABLE ALWAYS TRIGGER advance_stamp_routing_activation;

CREATE FUNCTION saas_control.lock_routed_placement(p_tenant uuid, p_generation bigint, p_stamp_id text)
RETURNS boolean LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    local_authority uuid;
    local_tenant uuid;
BEGIN
    IF p_stamp_id IS NULL OR p_stamp_id = ''
       OR NOT saas_control.lock_shared_placement(p_tenant, p_generation) THEN
        RETURN false;
    END IF;

    -- The cutover transaction locks placement first and then advances the guard.
    PERFORM 1 FROM saas_control.stamp_routing_guard WHERE singleton FOR SHARE;
    IF NOT FOUND THEN RETURN false; END IF;
    SELECT authority_id, dedicated_tenant_id INTO local_authority, local_tenant
    FROM saas_control.stamp_cutover_authority WHERE singleton;

    IF p_stamp_id COLLATE "C" = 'shared' THEN
        RETURN local_tenant IS NULL AND NOT EXISTS (
            SELECT FROM saas_control.stamp_cutover_plans WHERE phase = 'target-active'
        );
    END IF;
    RETURN local_tenant IS NOT NULL AND local_tenant = p_tenant
        AND local_authority::text COLLATE "C" = p_stamp_id
        AND EXISTS (
            SELECT FROM saas_control.stamp_cutover_plans
            WHERE tenant_id = p_tenant AND phase = 'target-active'
              AND target_authority = local_authority AND target_generation = p_generation
        );
END;
$$;

REVOKE ALL ON FUNCTION saas_control.lock_routed_placement(uuid, bigint, text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION saas_control.lock_shared_placement(uuid, bigint) FROM staffmatch_fenced_runtime;
GRANT EXECUTE ON FUNCTION saas_control.lock_routed_placement(uuid, bigint, text) TO staffmatch_fenced_runtime;

DO $$
DECLARE
    relation regclass;
BEGIN
    IF EXISTS (
        SELECT FROM pg_class c CROSS JOIN LATERAL aclexplode(c.relacl) acl
        WHERE c.oid = 'saas_control.stamp_routing_guard'::regclass AND acl.grantee <> c.relowner
        UNION ALL
        SELECT FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) acl
        WHERE (p.oid = 'saas_control.advance_stamp_routing_guard()'::regprocedure AND acl.grantee <> p.proowner)
           OR (p.oid = 'saas_control.lock_routed_placement(uuid,bigint,text)'::regprocedure
               AND acl.grantee NOT IN (p.proowner, 'staffmatch_fenced_runtime'::regrole::oid))
    ) THEN
        RAISE EXCEPTION 'Default ACL exposes private Stamp routing authorities' USING ERRCODE = '55000';
    END IF;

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
            ALTER POLICY shared_placement_generation ON %s
            USING ((SELECT saas_control.lock_routed_placement(
                NULLIF(pg_catalog.current_setting('app.current_tenant_id', true), '')::uuid,
                NULLIF(pg_catalog.current_setting('app.placement_generation', true), '')::bigint,
                NULLIF(pg_catalog.current_setting('app.current_stamp_id', true), '')
            )))
        $policy$, relation);
    END LOOP;
END;
$$;

COMMIT;
