BEGIN;

CREATE TABLE saas_control.stamp_cutover_authority (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    authority_id uuid NOT NULL UNIQUE
);

-- A one-way reservation. It survives tenant deletion attempts and is not a
-- controller queue: only the trusted database owner may provision a plan.
CREATE TABLE saas_control.stamp_cutover_plans (
    transfer_id uuid PRIMARY KEY,
    tenant_id uuid NOT NULL UNIQUE,
    source_authority uuid NOT NULL,
    target_authority uuid NOT NULL CHECK (source_authority <> target_authority),
    source_generation bigint NOT NULL CHECK (source_generation > 0),
    target_generation bigint NOT NULL CHECK (target_generation > source_generation),
    initial_local_generation bigint NOT NULL CHECK (initial_local_generation > 0
        AND initial_local_generation < target_generation),
    receipt_key bytea NOT NULL CHECK (octet_length(receipt_key) = 32),
    phase text NOT NULL CHECK (phase IN ('source-ready', 'source-fenced', 'target-staged', 'target-active')),
    transition_xid xid8,
    verified_manifest bytea CHECK (octet_length(verified_manifest) = 32),
    CHECK ((transition_xid IS NOT NULL) = (phase IN ('source-fenced', 'target-active'))),
    CHECK (
        (phase IN ('source-ready', 'source-fenced') AND verified_manifest IS NULL)
        OR phase = 'target-staged'
        OR (phase = 'target-active' AND verified_manifest IS NOT NULL)
    )
);

REVOKE ALL ON saas_control.stamp_cutover_authority, saas_control.stamp_cutover_plans FROM PUBLIC;

CREATE FUNCTION saas_control.protect_stamp_cutover_plan()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF TG_OP = 'UPDATE'
       AND (to_jsonb(NEW) - ARRAY['phase', 'transition_xid', 'verified_manifest']) =
           (to_jsonb(OLD) - ARRAY['phase', 'transition_xid', 'verified_manifest'])
       AND (
           (OLD.phase = 'source-ready' AND NEW.phase = 'source-fenced')
           OR (OLD.phase = 'target-staged' AND (
               (NEW.phase = 'target-staged' AND OLD.verified_manifest IS NULL AND NEW.verified_manifest IS NOT NULL)
               OR (NEW.phase = 'target-active' AND OLD.verified_manifest = NEW.verified_manifest)
           ))
       ) THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'Stamp cutover plan cannot be reset or reassigned' USING ERRCODE = '55000';
END;
$$;

CREATE TRIGGER protect_stamp_cutover_plan BEFORE UPDATE OR DELETE ON saas_control.stamp_cutover_plans
FOR EACH ROW EXECUTE FUNCTION saas_control.protect_stamp_cutover_plan();
ALTER TABLE saas_control.stamp_cutover_plans ENABLE ALWAYS TRIGGER protect_stamp_cutover_plan;
CREATE TRIGGER protect_stamp_cutover_plan_truncate BEFORE TRUNCATE ON saas_control.stamp_cutover_plans
FOR EACH STATEMENT EXECUTE FUNCTION saas_control.protect_stamp_cutover_plan();
ALTER TABLE saas_control.stamp_cutover_plans ENABLE ALWAYS TRIGGER protect_stamp_cutover_plan_truncate;

CREATE FUNCTION saas_control.protect_stamp_cutover_placement()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    plan saas_control.stamp_cutover_plans;
BEGIN
    SELECT * INTO plan FROM saas_control.stamp_cutover_plans
    WHERE tenant_id = CASE WHEN TG_OP = 'INSERT' THEN NEW.tenant_id ELSE OLD.tenant_id END
    FOR SHARE;
    IF NOT FOUND THEN
        IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
        RETURN NEW;
    END IF;
    IF TG_OP = 'UPDATE'
       AND plan.transition_xid = pg_current_xact_id_if_assigned()
       AND OLD.placement_generation = plan.initial_local_generation
       AND NEW.placement_generation = plan.target_generation
       AND (to_jsonb(NEW) - ARRAY['updated_at', 'isolation_mode', 'placement_generation']) =
           (to_jsonb(OLD) - ARRAY['updated_at', 'isolation_mode', 'placement_generation'])
       AND (
           (plan.phase = 'source-fenced' AND OLD.isolation_mode = 'shared_rls'
            AND NEW.isolation_mode = 'deployment_stamp')
           OR (plan.phase = 'target-active' AND OLD.isolation_mode = 'deployment_stamp'
               AND NEW.isolation_mode = 'shared_rls')
       ) THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'Placement is reserved by a one-way Stamp cutover' USING ERRCODE = '55000';
END;
$$;

CREATE TRIGGER protect_stamp_cutover_placement BEFORE INSERT OR UPDATE OR DELETE ON saas_control.tenant_placements
FOR EACH ROW EXECUTE FUNCTION saas_control.protect_stamp_cutover_placement();
ALTER TABLE saas_control.tenant_placements ENABLE ALWAYS TRIGGER protect_stamp_cutover_placement;

-- Owner only. The authority UUID and keyed proof are preconfigured on both
-- ends; this protocol never connects to a host supplied by a request.
CREATE FUNCTION saas_control.prepare_stamp_cutover(
    p_transfer uuid, p_tenant uuid, p_source uuid, p_target uuid,
    p_source_generation bigint, p_target_generation bigint, p_receipt_key bytea
) RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    local_authority uuid;
    local_generation bigint;
    expected_mode text;
    next_phase text;
BEGIN
    SELECT authority_id INTO local_authority FROM saas_control.stamp_cutover_authority WHERE singleton;
    IF local_authority IS NOT NULL AND local_authority = p_source AND p_source <> p_target THEN
        expected_mode := 'shared_rls';
        next_phase := 'source-ready';
    ELSIF local_authority IS NOT NULL AND local_authority = p_target AND p_source <> p_target THEN
        expected_mode := 'deployment_stamp';
        next_phase := 'target-staged';
    ELSE
        RAISE EXCEPTION 'This database is not a cutover authority for the plan' USING ERRCODE = '55000';
    END IF;

    -- Take the same lock as cutover and force a new row version. An older RR
    -- writer must not miss the plan's newly installed placement guard.
    UPDATE saas_control.tenant_placements
    SET updated_at = clock_timestamp()
    WHERE tenant_id = p_tenant AND isolation_mode = expected_mode
      AND placement_generation < p_target_generation
      AND (expected_mode <> 'shared_rls' OR placement_generation = p_source_generation)
    RETURNING placement_generation INTO local_generation;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Cutover requires the expected source or a closed target placement' USING ERRCODE = '55000';
    END IF;
    INSERT INTO saas_control.stamp_cutover_plans (
        transfer_id, tenant_id, source_authority, target_authority, source_generation,
        target_generation, initial_local_generation, receipt_key, phase
    ) VALUES (
        p_transfer, p_tenant, p_source, p_target, p_source_generation,
        p_target_generation, local_generation, p_receipt_key, next_phase
    );
END;
$$;

CREATE FUNCTION saas_control.seal_stamp_source(p_transfer uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    plan saas_control.stamp_cutover_plans;
BEGIN
    -- All placement changes lock placement before plan. FOR UPDATE waits
    -- for both read and write holders admitted by migration 028.
    PERFORM 1 FROM saas_control.tenant_placements p
    JOIN saas_control.stamp_cutover_plans c USING (tenant_id)
    WHERE c.transfer_id = p_transfer AND c.phase IN ('source-ready', 'source-fenced')
    FOR UPDATE OF p;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No source placement for this cutover' USING ERRCODE = '55000';
    END IF;
    SELECT * INTO STRICT plan FROM saas_control.stamp_cutover_plans
    WHERE transfer_id = p_transfer FOR UPDATE;
    IF plan.phase = 'source-fenced' THEN RETURN; END IF;
    PERFORM set_config('synchronous_commit', 'on', true);
    UPDATE saas_control.stamp_cutover_plans
    SET phase = 'source-fenced', transition_xid = pg_current_xact_id()
    WHERE transfer_id = p_transfer;
    UPDATE saas_control.tenant_placements
    SET isolation_mode = 'deployment_stamp', placement_generation = plan.target_generation
    WHERE tenant_id = plan.tenant_id;
END;
$$;

CREATE FUNCTION saas_control.stamp_cutover_authenticator(plan saas_control.stamp_cutover_plans)
RETURNS bytea LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT public.hmac(
        convert_to(format('staffmatch-stamp-source-fenced-v1|%s|%s|%s|%s|%s|%s',
            plan.transfer_id, plan.tenant_id, plan.source_authority, plan.target_authority,
            plan.source_generation, plan.target_generation), 'UTF8'),
        plan.receipt_key, 'sha256'
    )
$$;

CREATE FUNCTION saas_control.valid_stamp_cutover_receipt(
    plan saas_control.stamp_cutover_plans, p_receipt bytea
) RETURNS boolean LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    expected bytea;
    differences integer := 0;
BEGIN
    IF p_receipt IS NULL OR octet_length(p_receipt) <> 32 THEN RETURN false; END IF;
    expected := saas_control.stamp_cutover_authenticator(plan);
    FOR i IN 0 .. 31 LOOP
        differences := differences | (get_byte(expected, i) # get_byte(p_receipt, i));
    END LOOP;
    RETURN differences = 0;
END;
$$;

CREATE FUNCTION saas_control.export_stamp_fence_receipt(p_transfer uuid)
RETURNS bytea LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    plan saas_control.stamp_cutover_plans;
BEGIN
    SELECT * INTO plan FROM saas_control.stamp_cutover_plans WHERE transfer_id = p_transfer;
    IF NOT FOUND OR plan.phase <> 'source-fenced'
       OR plan.transition_xid = pg_current_xact_id_if_assigned()
       OR NOT EXISTS (
           SELECT FROM saas_control.tenant_placements p
           WHERE p.tenant_id = plan.tenant_id AND p.isolation_mode = 'deployment_stamp'
             AND p.placement_generation = plan.target_generation
       ) THEN
        RAISE EXCEPTION 'A committed source fence is required' USING ERRCODE = '55000';
    END IF;
    -- Flush a WAL record ordered after the observed commit, even when the
    -- caller of seal overrode synchronous_commit. This is local durability,
    -- not a guarantee about asynchronous replicas or restored snapshots.
    IF pg_is_in_recovery() OR current_setting('fsync') <> 'on' THEN
        RAISE EXCEPTION 'Fence receipt requires a writable, durable source' USING ERRCODE = '55000';
    END IF;
    PERFORM pg_logical_emit_message(false, 'staffmatch.stamp-cutover.receipt-barrier', '\x'::bytea, true);
    RETURN saas_control.stamp_cutover_authenticator(plan);
END;
$$;

-- Owner/verifier only: the manifest is an external data-verification
-- attestation, recorded after authenticating the committed source fence.
CREATE FUNCTION saas_control.verify_stamp_target(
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
    IF plan.verified_manifest IS NULL THEN
        UPDATE saas_control.stamp_cutover_plans SET verified_manifest = p_manifest WHERE transfer_id = p_transfer;
    END IF;
END;
$$;

CREATE FUNCTION saas_control.activate_stamp_target(p_transfer uuid, p_receipt bytea, p_manifest bytea)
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

REVOKE ALL ON FUNCTION saas_control.protect_stamp_cutover_plan(), saas_control.protect_stamp_cutover_placement(),
    saas_control.prepare_stamp_cutover(uuid, uuid, uuid, uuid, bigint, bigint, bytea),
    saas_control.seal_stamp_source(uuid), saas_control.export_stamp_fence_receipt(uuid),
    saas_control.stamp_cutover_authenticator(saas_control.stamp_cutover_plans),
    saas_control.valid_stamp_cutover_receipt(saas_control.stamp_cutover_plans, bytea),
    saas_control.verify_stamp_target(uuid, bytea, bytea),
    saas_control.activate_stamp_target(uuid, bytea, bytea) FROM PUBLIC;

-- Refuse a schema owner's custom defaults that would accidentally delegate
-- the receipt key, private helpers, or transition authority.
DO $$
BEGIN
    PERFORM public.hmac('\x'::bytea, '\x'::bytea, 'sha256'::text);
    IF EXISTS (
        SELECT FROM pg_class c CROSS JOIN LATERAL aclexplode(c.relacl) acl
        WHERE c.oid IN ('saas_control.stamp_cutover_authority'::regclass, 'saas_control.stamp_cutover_plans'::regclass)
          AND acl.grantee <> c.relowner
        UNION ALL
        SELECT FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) acl
        WHERE p.pronamespace = 'saas_control'::regnamespace
          AND p.proname IN (
              'protect_stamp_cutover_plan', 'protect_stamp_cutover_placement', 'prepare_stamp_cutover', 'seal_stamp_source',
              'export_stamp_fence_receipt', 'stamp_cutover_authenticator', 'valid_stamp_cutover_receipt',
              'verify_stamp_target', 'activate_stamp_target'
          ) AND acl.grantee <> p.proowner
    ) THEN
        RAISE EXCEPTION 'Default ACL exposes the private Stamp cutover authorities' USING ERRCODE = '55000';
    END IF;
END;
$$;

COMMIT;
