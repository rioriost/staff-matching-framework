BEGIN;

-- Drain the reveal RPC's serializer-before-ledger order before touching either
-- table. An installation with still-active transactions must retry cutover.
LOCK TABLE pii_vault.pii_audit_chain_serializers, pii_vault.pii_access_audit_ledger
    IN ACCESS EXCLUSIVE MODE NOWAIT;

DO $$
BEGIN
    IF EXISTS (
        SELECT FROM pg_catalog.pg_class
        WHERE oid IN ('pii_vault.pii_access_audit_ledger'::regclass, 'pii_vault.pii_audit_chain_serializers'::regclass)
          AND (relowner <> current_user::regrole OR NOT relrowsecurity OR NOT relforcerowsecurity)
    ) OR EXISTS (
        SELECT FROM pg_catalog.pg_proc
        WHERE oid = 'pii_vault.reveal_staff_contact(uuid,uuid,text,uuid)'::regprocedure
          AND proowner <> current_user::regrole
    ) THEN
        RAISE EXCEPTION 'PII_AUDIT_CHAIN_CUTOVER: require the shared owner and FORCE RLS'
            USING ERRCODE = '55000';
    END IF;
END;
$$;

ALTER TABLE pii_vault.pii_access_audit_ledger ADD COLUMN previous_hash BYTEA, ADD COLUMN entry_hash BYTEA;
ALTER TABLE pii_vault.pii_audit_chain_serializers
    ADD COLUMN legacy_rows BIGINT NOT NULL DEFAULT 0 CHECK (legacy_rows >= 0),
    ADD COLUMN legacy_hash BYTEA NOT NULL DEFAULT decode(repeat('00', 32), 'hex') CHECK (octet_length(legacy_hash) = 32),
    ADD CONSTRAINT pia_chain_tenant_archive UNIQUE (tenant_id, legacy_hash);

-- The versioned record encoding uses network-order numbers, binary IP/times,
-- and fixed-length hashes of variable-length UTF-8 fields.
CREATE FUNCTION pii_vault.audit_payload_hash(r pii_vault.pii_access_audit_ledger)
RETURNS BYTEA
LANGUAGE sql IMMUTABLE STRICT SECURITY INVOKER SET search_path = pg_catalog, pg_temp
AS $$
    SELECT sha256(
        convert_to('staffmatch.audit.payload.v1', 'UTF8')
        || int8send(r.audit_id) || uuid_send(r.tenant_id) || uuid_send(r.operator_id)
        || sha256(convert_to(r.operator_role, 'UTF8')) || uuid_send(r.staff_id) || uuid_send(r.proposal_id)
        || sha256(convert_to(r.purpose_code, 'UTF8')) || sha256(inet_send(r.client_ip)) || timestamptz_send(r.revealed_at)
        || CASE WHEN r.authorization_id IS NULL THEN '\x00'::bytea
                ELSE '\x01'::bytea || uuid_send(r.authorization_id) END
    )
$$;

CREATE FUNCTION pii_vault.audit_link_hash(r pii_vault.pii_access_audit_ledger)
RETURNS BYTEA
LANGUAGE sql IMMUTABLE STRICT SECURITY INVOKER SET search_path = pg_catalog, pg_temp
AS $$
    SELECT sha256(
        convert_to('staffmatch.audit.link.v1', 'UTF8')
        || int8send(r.chain_sequence)
        || CASE WHEN r.previous_audit_id IS NULL THEN '\x00'::bytea
                ELSE '\x01'::bytea || int8send(r.previous_audit_id) END
        || r.previous_hash || pii_vault.audit_payload_hash(r)
    )
$$;

REVOKE ALL ON FUNCTION pii_vault.audit_payload_hash(pii_vault.pii_access_audit_ledger),
    pii_vault.audit_link_hash(pii_vault.pii_access_audit_ledger) FROM PUBLIC;

-- The lock prevents any other session from seeing these transactional RLS
-- changes. An owner with NOBYPASSRLS must include even invisible legacy rows.
ALTER TABLE pii_vault.pii_access_audit_ledger NO FORCE ROW LEVEL SECURITY;
ALTER TABLE pii_vault.pii_audit_chain_serializers NO FORCE ROW LEVEL SECURITY;
DO $$
DECLARE
    v_tenant UUID;
    event pii_vault.pii_access_audit_ledger;
    v_tip BYTEA;
    v_legacy_rows BIGINT;
BEGIN
    FOR v_tenant IN SELECT DISTINCT tenant_id FROM pii_vault.pii_access_audit_ledger LOOP
        v_tip := decode(repeat('00', 32), 'hex');
        v_legacy_rows := 0;
        -- Audit ID specifies a deterministic snapshot encoding only. It does
        -- not assert a historical ordering; the legacy rows remain unlinked.
        FOR event IN SELECT * FROM pii_vault.pii_access_audit_ledger
            WHERE tenant_id = v_tenant AND chain_sequence IS NULL ORDER BY audit_id LOOP
            IF v_legacy_rows = 0 THEN
                v_tip := sha256(convert_to('staffmatch.audit.archive.v1', 'UTF8') || uuid_send(v_tenant));
            END IF;
            v_tip := sha256(v_tip || pii_vault.audit_payload_hash(event));
            v_legacy_rows := v_legacy_rows + 1;
        END LOOP;
        IF v_legacy_rows > 0 THEN
            INSERT INTO pii_vault.pii_audit_chain_serializers (tenant_id, legacy_rows, legacy_hash)
            VALUES (v_tenant, v_legacy_rows, v_tip)
            ON CONFLICT (tenant_id) DO UPDATE SET legacy_rows = EXCLUDED.legacy_rows, legacy_hash = EXCLUDED.legacy_hash;
        END IF;
        FOR event IN SELECT * FROM pii_vault.pii_access_audit_ledger
            WHERE tenant_id = v_tenant AND chain_sequence IS NOT NULL ORDER BY chain_sequence LOOP
            event.previous_hash := v_tip;
            v_tip := pii_vault.audit_link_hash(event);
            UPDATE pii_vault.pii_access_audit_ledger
            SET previous_hash = event.previous_hash, entry_hash = v_tip WHERE audit_id = event.audit_id;
        END LOOP;
    END LOOP;
END;
$$;
ALTER TABLE pii_vault.pii_access_audit_ledger FORCE ROW LEVEL SECURITY;
ALTER TABLE pii_vault.pii_audit_chain_serializers FORCE ROW LEVEL SECURITY;

ALTER TABLE pii_vault.pii_access_audit_ledger
    ADD COLUMN archive_hash_anchor BYTEA GENERATED ALWAYS AS
        (CASE WHEN chain_sequence = 1 THEN previous_hash END) STORED,
    ADD CONSTRAINT pia_chain_hash_shape CHECK (
        CASE WHEN chain_sequence IS NULL THEN previous_hash IS NULL AND entry_hash IS NULL
             ELSE previous_hash IS NOT NULL AND octet_length(previous_hash) = 32
                  AND entry_hash IS NOT NULL AND octet_length(entry_hash) = 32
        END
    ),
    ADD CONSTRAINT pia_chain_hashed_record UNIQUE (tenant_id, chain_sequence, audit_id, entry_hash),
    ADD CONSTRAINT pia_chain_hashed_predecessor
        FOREIGN KEY (tenant_id, previous_chain_sequence, previous_audit_id, previous_hash)
        REFERENCES pii_vault.pii_access_audit_ledger (tenant_id, chain_sequence, audit_id, entry_hash),
    ADD CONSTRAINT pia_chain_archive_anchor FOREIGN KEY (tenant_id, archive_hash_anchor)
        REFERENCES pii_vault.pii_audit_chain_serializers (tenant_id, legacy_hash);
ALTER TABLE pii_vault.pii_access_audit_ledger
    DROP CONSTRAINT pia_chain_predecessor, DROP CONSTRAINT pia_chain_record;

CREATE OR REPLACE FUNCTION pii_vault.assign_pii_audit_chain_link()
RETURNS trigger
LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
SET enable_sort = off
AS $$
DECLARE
    v_tip_sequence BIGINT;
    v_tip_id BIGINT;
    v_tip_hash BYTEA;
BEGIN
    IF TG_OP = 'TRUNCATE' OR (TG_OP = 'DELETE' AND OLD.chain_sequence IS NULL) THEN
        RAISE EXCEPTION 'The archived PII audit snapshot cannot be removed' USING ERRCODE = '23514';
    ELSIF TG_OP = 'DELETE' THEN
        RETURN OLD;
    ELSIF TG_OP = 'UPDATE' THEN
        IF ROW(NEW.tenant_id, NEW.audit_id, NEW.chain_sequence, NEW.previous_audit_id, NEW.previous_hash, NEW.entry_hash)
            IS DISTINCT FROM ROW(OLD.tenant_id, OLD.audit_id, OLD.chain_sequence, OLD.previous_audit_id, OLD.previous_hash, OLD.entry_hash) THEN
            RAISE EXCEPTION 'PII audit record identifiers and chain links cannot change' USING ERRCODE = '23514';
        END IF;
        IF ROW(NEW.operator_id, NEW.operator_role, NEW.staff_id, NEW.proposal_id, NEW.purpose_code,
               NEW.client_ip, NEW.revealed_at, NEW.authorization_id)
            IS DISTINCT FROM ROW(OLD.operator_id, OLD.operator_role, OLD.staff_id, OLD.proposal_id, OLD.purpose_code,
                                 OLD.client_ip, OLD.revealed_at, OLD.authorization_id) THEN
            RAISE EXCEPTION 'PII audit event payload cannot change' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
    END IF;
    IF NEW.chain_sequence IS NOT NULL OR NEW.previous_audit_id IS NOT NULL
        OR NEW.previous_hash IS NOT NULL OR NEW.entry_hash IS NOT NULL THEN
        RAISE EXCEPTION 'PII audit chain links are assigned by the ledger' USING ERRCODE = '23514';
    END IF;
    INSERT INTO pii_vault.pii_audit_chain_serializers (tenant_id) VALUES (NEW.tenant_id)
    ON CONFLICT (tenant_id) DO UPDATE SET last_writer = EXCLUDED.last_writer
    WHERE pii_audit_chain_serializers.last_writer <> EXCLUDED.last_writer;

    SELECT a.chain_sequence, a.audit_id, a.entry_hash INTO v_tip_sequence, v_tip_id, v_tip_hash
    FROM pii_vault.pii_access_audit_ledger a
    WHERE a.tenant_id = NEW.tenant_id AND a.chain_sequence IS NOT NULL
    ORDER BY a.chain_sequence DESC LIMIT 1;
    IF NOT FOUND THEN
        SELECT legacy_hash INTO STRICT v_tip_hash FROM pii_vault.pii_audit_chain_serializers
        WHERE tenant_id = NEW.tenant_id;
    END IF;
    NEW.chain_sequence := COALESCE(v_tip_sequence, 0) + 1;
    NEW.previous_audit_id := v_tip_id;
    NEW.previous_hash := v_tip_hash;
    NEW.entry_hash := pii_vault.audit_link_hash(NEW);
    RETURN NEW;
END;
$$;

CREATE FUNCTION pii_vault.freeze_pii_audit_legacy_snapshot()
RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF TG_OP = 'DELETE' AND OLD.legacy_rows > 0 THEN
        RAISE EXCEPTION 'The archived PII audit snapshot cannot be removed' USING ERRCODE = '23514';
    ELSIF TG_OP = 'DELETE' THEN
        RETURN OLD;
    ELSIF TG_OP = 'INSERT' THEN
        IF NEW.legacy_rows <> 0 OR NEW.legacy_hash <> decode(repeat('00', 32), 'hex') THEN
            RAISE EXCEPTION 'Archived PII audit snapshots are assigned only during cutover' USING ERRCODE = '23514';
        END IF;
    ELSIF (NEW.tenant_id, NEW.legacy_rows, NEW.legacy_hash) IS DISTINCT FROM (OLD.tenant_id, OLD.legacy_rows, OLD.legacy_hash) THEN
        RAISE EXCEPTION 'The archived PII audit snapshot cannot change' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION pii_vault.freeze_pii_audit_legacy_snapshot() FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (
        SELECT FROM pg_catalog.pg_proc p CROSS JOIN LATERAL pg_catalog.aclexplode(p.proacl) acl
        WHERE p.oid IN (
            'pii_vault.audit_payload_hash(pii_vault.pii_access_audit_ledger)'::regprocedure,
            'pii_vault.audit_link_hash(pii_vault.pii_access_audit_ledger)'::regprocedure,
            'pii_vault.freeze_pii_audit_legacy_snapshot()'::regprocedure
        ) AND acl.grantee <> p.proowner
    ) THEN
        RAISE EXCEPTION 'PII_AUDIT_CHAIN_CUTOVER: default ACL would expose private hash functions' USING ERRCODE = '55000';
    END IF;
END;
$$;

DROP TRIGGER preserve_pii_audit_chain_link ON pii_vault.pii_access_audit_ledger;
CREATE TRIGGER preserve_pii_audit_chain_link BEFORE UPDATE ON pii_vault.pii_access_audit_ledger
    FOR EACH ROW EXECUTE FUNCTION pii_vault.assign_pii_audit_chain_link();
CREATE TRIGGER preserve_pii_audit_legacy_row BEFORE DELETE ON pii_vault.pii_access_audit_ledger
    FOR EACH ROW EXECUTE FUNCTION pii_vault.assign_pii_audit_chain_link();
CREATE TRIGGER preserve_pii_audit_ledger_before_truncate BEFORE TRUNCATE ON pii_vault.pii_access_audit_ledger
    FOR EACH STATEMENT EXECUTE FUNCTION pii_vault.assign_pii_audit_chain_link();
CREATE TRIGGER preserve_pii_audit_legacy_snapshot BEFORE INSERT OR UPDATE OR DELETE ON pii_vault.pii_audit_chain_serializers
    FOR EACH ROW EXECUTE FUNCTION pii_vault.freeze_pii_audit_legacy_snapshot();
COMMIT;
