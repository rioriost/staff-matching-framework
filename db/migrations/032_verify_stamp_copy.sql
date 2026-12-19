BEGIN;

-- Preserve in-flight plans created under the original external-attestation
-- contract. Newly prepared plans must also match the local staged data.
ALTER TABLE saas_control.stamp_cutover_plans
    ADD COLUMN verify_local_copy boolean NOT NULL DEFAULT false;
ALTER TABLE saas_control.stamp_cutover_plans
    ALTER COLUMN verify_local_copy SET DEFAULT true;

CREATE FUNCTION saas_control.stamp_copy_relations()
RETURNS TABLE (namespace name, relation name, relation_oid oid)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT n.nspname, c.relname, c.oid
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = 'tenant_id' AND NOT a.attisdropped
    WHERE c.relkind IN ('r', 'p') AND NOT c.relispartition
      AND n.nspname IN ('public', 'saas_control', 'matching_core', 'contract_finance', 'pii_vault')
      AND (n.nspname, c.relname) NOT IN (
          ('public', 'saas_tenants'),
          ('public', 'saas_tenant_subscriptions'),
          ('public', 'saas_deployment_stack_events'),
          ('saas_control', 'tenants'),
          ('saas_control', 'tenant_placements'),
          ('saas_control', 'placement_generation_history'),
          ('saas_control', 'stamp_cutover_plans')
      )
    ORDER BY n.nspname COLLATE "C", c.relname COLLATE "C"
$$;

CREATE FUNCTION saas_control.fold_stamp_copy_hash(previous bytea, item bytea)
RETURNS bytea LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE SET search_path = pg_catalog, pg_temp AS $$
    SELECT sha256(previous || item)
$$;

CREATE AGGREGATE saas_control.stamp_copy_hash(bytea) (
    SFUNC = saas_control.fold_stamp_copy_hash,
    STYPE = bytea,
    INITCOND = '\x',
    PARALLEL = SAFE
);

-- The same version and projection are required on both authorities. Hash the
-- ordered multiset of full row digests in the database; do not export rows.
-- With row_security=off, a role subject to RLS errors instead of hashing an
-- invisible subset. This is an invoker helper, not a new RLS bypass.
CREATE FUNCTION saas_control.stamp_copy_manifest(p_transfer uuid)
RETURNS bytea LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp
SET row_security = off SET TimeZone = 'UTC' SET DateStyle = 'ISO, YMD'
SET IntervalStyle = 'iso_8601' SET extra_float_digits = 3 SET bytea_output = 'hex' AS $$
DECLARE
    plan saas_control.stamp_cutover_plans;
    local_authority uuid;
    local_tenant uuid;
    rel record;
    columns jsonb;
    projection text;
    row_count bigint;
    table_digest bytea;
    manifest bytea;
BEGIN
    SELECT * INTO plan FROM saas_control.stamp_cutover_plans WHERE transfer_id = p_transfer;
    SELECT authority_id, dedicated_tenant_id INTO local_authority, local_tenant
        FROM saas_control.stamp_cutover_authority WHERE singleton;
    IF NOT COALESCE(
        (plan.phase = 'source-fenced' AND plan.transition_xid IS DISTINCT FROM pg_current_xact_id_if_assigned()
            AND local_authority = plan.source_authority AND local_tenant IS NULL)
        OR (plan.phase = 'target-staged' AND local_authority = plan.target_authority AND local_tenant = plan.tenant_id),
        false
    ) THEN
        RAISE EXCEPTION 'A committed source fence or matching staged target is required' USING ERRCODE = '55000';
    END IF;

    manifest := sha256(convert_to(format('staffmatch-stamp-copy-v1|%s|%s|%s|%s|%s|%s',
        plan.transfer_id, plan.tenant_id, plan.source_authority, plan.target_authority,
        plan.source_generation, plan.target_generation), 'UTF8'));
    FOR rel IN SELECT * FROM saas_control.stamp_copy_relations() LOOP
        -- A serializer's writer xid is local to its database. The tenant's
        -- archived count/hash and every ledger row still participate.
        projection := CASE WHEN rel.namespace = 'pii_vault' AND rel.relation = 'pii_audit_chain_serializers'
            THEN 'to_jsonb(t) - ''last_writer''' ELSE 'to_jsonb(t)' END;
        SELECT jsonb_agg(jsonb_build_array(attname, format_type(atttypid, atttypmod), attgenerated, attnotnull) ORDER BY attnum)
        INTO columns
        FROM pg_attribute
        WHERE attrelid = rel.relation_oid AND attnum > 0 AND NOT attisdropped;
        EXECUTE format(
            'SELECT count(*), saas_control.stamp_copy_hash(item ORDER BY item)
             FROM (SELECT sha256(convert_to(%s::text, ''UTF8'')) AS item
                   FROM %I.%I AS t WHERE t.tenant_id = $1) AS rows',
            '(' || projection || ')', rel.namespace, rel.relation
        ) INTO STRICT row_count, table_digest USING plan.tenant_id;
        manifest := sha256(manifest
            || sha256(convert_to(jsonb_build_array(rel.namespace, rel.relation, columns)::text, 'UTF8'))
            || int8send(row_count) || table_digest);
    END LOOP;
    RETURN manifest;
END;
$$;

CREATE FUNCTION saas_control.require_stamp_copy_match(p_transfer uuid, p_manifest bytea)
RETURNS void LANGUAGE plpgsql VOLATILE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    rel record;
BEGIN
    -- READ COMMITTED takes a fresh snapshot after every in-flight load has
    -- drained. Keep the staged data stable through the transition commit.
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'Stamp copy verification requires READ COMMITTED' USING ERRCODE = '55000';
    END IF;
    FOR rel IN SELECT * FROM saas_control.stamp_copy_relations() LOOP
        EXECUTE format('LOCK TABLE %I.%I IN SHARE MODE', rel.namespace, rel.relation);
    END LOOP;
    IF saas_control.stamp_copy_manifest(p_transfer) IS DISTINCT FROM p_manifest THEN
        RAISE EXCEPTION 'Staged Stamp data does not match the source manifest' USING ERRCODE = '55000';
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION saas_control.verify_stamp_target(
    p_transfer uuid, p_receipt bytea, p_manifest bytea
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    plan saas_control.stamp_cutover_plans;
BEGIN
    SELECT * INTO plan FROM saas_control.stamp_cutover_plans WHERE transfer_id = p_transfer FOR UPDATE;
    IF NOT FOUND OR plan.phase NOT IN ('target-staged', 'target-active')
       OR NOT saas_control.valid_stamp_cutover_receipt(plan, p_receipt)
       OR p_manifest IS NULL OR octet_length(p_manifest) <> 32
       OR (plan.verified_manifest IS NOT NULL AND plan.verified_manifest <> p_manifest) THEN
        RAISE EXCEPTION 'Target data verification rejected' USING ERRCODE = '55000';
    END IF;
    IF plan.phase = 'target-staged' AND plan.verify_local_copy THEN
        PERFORM saas_control.require_stamp_copy_match(p_transfer, p_manifest);
    END IF;
    IF plan.verified_manifest IS NULL THEN
        UPDATE saas_control.stamp_cutover_plans SET verified_manifest = p_manifest WHERE transfer_id = p_transfer;
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION saas_control.activate_stamp_target(p_transfer uuid, p_receipt bytea, p_manifest bytea)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    plan saas_control.stamp_cutover_plans;
BEGIN
    PERFORM 1 FROM saas_control.tenant_placements p
    JOIN saas_control.stamp_cutover_plans c USING (tenant_id)
    WHERE c.transfer_id = p_transfer AND c.phase IN ('target-staged', 'target-active')
    FOR UPDATE OF p;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No target placement for this cutover' USING ERRCODE = '55000';
    END IF;
    SELECT * INTO STRICT plan FROM saas_control.stamp_cutover_plans
    WHERE transfer_id = p_transfer FOR UPDATE;
    IF NOT saas_control.valid_stamp_cutover_receipt(plan, p_receipt)
       OR plan.verified_manifest IS NULL OR plan.verified_manifest IS DISTINCT FROM p_manifest THEN
        RAISE EXCEPTION 'Target activation requires verified data and a matching source receipt' USING ERRCODE = '55000';
    END IF;
    IF plan.phase = 'target-active' THEN RETURN plan.target_generation; END IF;
    IF plan.verify_local_copy THEN
        PERFORM saas_control.require_stamp_copy_match(p_transfer, p_manifest);
    END IF;
    PERFORM set_config('synchronous_commit', 'on', true);
    UPDATE saas_control.stamp_cutover_plans
    SET phase = 'target-active', transition_xid = pg_current_xact_id()
    WHERE transfer_id = p_transfer;
    UPDATE saas_control.tenant_placements
    SET isolation_mode = 'shared_rls', placement_generation = plan.target_generation
    WHERE tenant_id = plan.tenant_id;
    RETURN plan.target_generation;
END;
$$;

REVOKE ALL ON FUNCTION saas_control.stamp_copy_relations(),
    saas_control.fold_stamp_copy_hash(bytea, bytea), saas_control.stamp_copy_hash(bytea),
    saas_control.stamp_copy_manifest(uuid), saas_control.require_stamp_copy_match(uuid, bytea) FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (
        SELECT FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) acl
        WHERE p.pronamespace = 'saas_control'::regnamespace
          AND p.proname IN ('stamp_copy_relations', 'fold_stamp_copy_hash', 'stamp_copy_hash',
              'stamp_copy_manifest', 'require_stamp_copy_match') AND acl.grantee <> p.proowner
    ) THEN
        RAISE EXCEPTION 'Default ACL exposes private Stamp copy verification' USING ERRCODE = '55000';
    END IF;
END;
$$;

COMMIT;
