BEGIN;

CREATE FUNCTION saas_control.stamp_publication_tables(p_transfer uuid)
RETURNS TABLE (namespace name, relation name, tenant_id uuid)
LANGUAGE plpgsql VOLATILE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    plan saas_control.stamp_cutover_plans;
    rel record;
    found_relation boolean := false;
BEGIN
    -- Placement is always locked before the plan, as in source sealing.
    PERFORM 1 FROM saas_control.tenant_placements p
    JOIN saas_control.stamp_cutover_plans c ON c.tenant_id = p.tenant_id
    WHERE c.transfer_id = p_transfer AND p.isolation_mode = 'shared_rls'
      AND p.placement_generation = c.source_generation
    FOR SHARE OF p;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Publication requires the current shared source placement' USING ERRCODE = '55000';
    END IF;
    SELECT * INTO plan FROM saas_control.stamp_cutover_plans c WHERE c.transfer_id = p_transfer FOR SHARE;
    IF NOT FOUND OR plan.phase <> 'source-ready' OR NOT plan.verify_local_copy OR NOT EXISTS (
        SELECT FROM saas_control.stamp_cutover_authority a
        WHERE a.singleton AND a.authority_id = plan.source_authority AND a.dedicated_tenant_id IS NULL
        FOR SHARE
    ) THEN
        RAISE EXCEPTION 'Publication requires a locally verified cutover prepared on the shared source' USING ERRCODE = '55000';
    END IF;

    FOR rel IN SELECT * FROM saas_control.stamp_copy_relations() LOOP
        EXECUTE format('LOCK TABLE %I.%I IN SHARE UPDATE EXCLUSIVE MODE', rel.namespace, rel.relation);
        IF NOT EXISTS (
            SELECT FROM pg_class c
            JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = 'tenant_id' AND NOT a.attisdropped
            WHERE c.oid = to_regclass(format('%I.%I', rel.namespace, rel.relation))
              AND c.oid = rel.relation_oid AND c.relkind = 'r' AND NOT c.relispartition
              AND c.relpersistence = 'p' AND a.atttypid = 'uuid'::regtype
              AND a.attnotnull AND a.attgenerated = ''
              AND (c.relreplident = 'f' OR EXISTS (
                  SELECT FROM pg_index i
                  CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY AS k(attnum, key_position)
                  WHERE i.indrelid = c.oid AND i.indisvalid AND i.indisready AND i.indislive
                    AND ((c.relreplident = 'd' AND i.indisprimary) OR (c.relreplident = 'i' AND i.indisreplident))
                    AND k.key_position <= i.indnkeyatts AND k.attnum = a.attnum
              ))
        ) THEN
            RAISE EXCEPTION 'Stamp publication requires a logged table and an UPDATE/DELETE replica identity containing tenant_id: %.%',
                rel.namespace, rel.relation USING ERRCODE = '55000';
        END IF;
        found_relation := true;
        RETURN QUERY SELECT rel.namespace::name, rel.relation::name, plan.tenant_id;
    END LOOP;
    IF NOT found_relation THEN
        RAISE EXCEPTION 'No tenant relations were found for the Stamp publication' USING ERRCODE = '55000';
    END IF;
END;
$$;

-- Publication DDL is opt-in. No slot, login, credentials, network connection
-- or privilege is created here.
CREATE FUNCTION saas_control.prepare_stamp_publication(p_transfer uuid)
RETURNS name LANGUAGE plpgsql VOLATILE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    publication_name name := 'staffmatch_stamp_' || replace(p_transfer::text, '-', '');
    table_list text;
BEGIN
    IF current_setting('wal_level') <> 'logical' OR pg_is_in_recovery() THEN
        RAISE EXCEPTION 'Stamp publication requires a logical-WAL writer' USING ERRCODE = '55000';
    END IF;
    SELECT string_agg(format('%I.%I WHERE (tenant_id = %L::uuid)', r.namespace, r.relation, r.tenant_id),
                      ', ' ORDER BY r.namespace COLLATE "C", r.relation COLLATE "C")
    INTO table_list
    FROM saas_control.stamp_publication_tables(p_transfer) r;
    EXECUTE format('CREATE PUBLICATION %I FOR TABLE %s WITH (publish = %L)',
        publication_name, table_list, 'insert,update,delete');
    RETURN publication_name;
END;
$$;

REVOKE ALL ON FUNCTION saas_control.stamp_publication_tables(uuid), saas_control.prepare_stamp_publication(uuid) FROM PUBLIC;
DO $$
BEGIN
    IF EXISTS (
        SELECT FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) acl
        WHERE p.oid IN ('saas_control.stamp_publication_tables(uuid)'::regprocedure,
                        'saas_control.prepare_stamp_publication(uuid)'::regprocedure)
          AND acl.grantee <> p.proowner
    ) THEN
        RAISE EXCEPTION 'Default ACL exposes private Stamp publication authority' USING ERRCODE = '55000';
    END IF;
END;
$$;

COMMIT;
