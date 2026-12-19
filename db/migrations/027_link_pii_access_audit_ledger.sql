BEGIN;

-- A BIGSERIAL identity does not establish historical commit order. Adding a
-- NOT NULL column with no default checks the physical rows, even under FORCE
-- RLS, and takes the table lock through the rest of this empty-ledger cutover.
DO $$
BEGIN
    ALTER TABLE pii_vault.pii_access_audit_ledger ADD COLUMN chain_sequence BIGINT NOT NULL;
EXCEPTION WHEN not_null_violation THEN
    RAISE EXCEPTION 'PII_AUDIT_CHAIN_CUTOVER: existing audit rows have no verified tenant-local order'
        USING ERRCODE = '55000', HINT = 'Preserve the ledger; do not discard or renumber historical rows.';
END;
$$;

-- The existing definer, which must also own the ledger, is the only application
-- path to this private state. Do not create grants to reconcile different owners.
DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM pg_catalog.pg_proc
         WHERE oid = 'pii_vault.reveal_staff_contact(uuid,uuid,text,uuid)'::regprocedure
           AND proowner <> current_user::regrole
    ) OR EXISTS (
        SELECT 1 FROM pg_catalog.pg_class
         WHERE oid = 'pii_vault.pii_access_audit_ledger'::regclass
           AND relowner <> current_user::regrole
    ) THEN
        RAISE EXCEPTION 'PII_AUDIT_CHAIN_CUTOVER: migrate as the shared ledger and reveal RPC owner'
            USING ERRCODE = '55000';
    END IF;
    IF EXISTS (
        SELECT 1
        FROM pg_catalog.pg_class c
        CROSS JOIN LATERAL (
            SELECT grantee, privilege_type FROM pg_catalog.aclexplode(c.relacl)
            UNION ALL
            SELECT acl.grantee, acl.privilege_type
            FROM pg_catalog.pg_attribute a CROSS JOIN LATERAL pg_catalog.aclexplode(a.attacl) AS acl
            WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
        ) AS acl
        WHERE c.oid = 'pii_vault.pii_access_audit_ledger'::regclass
          AND acl.privilege_type = 'INSERT' AND acl.grantee <> c.relowner
    ) THEN
        RAISE EXCEPTION 'PII_AUDIT_CHAIN_CUTOVER: unsupported direct ledger INSERT grant'
            USING ERRCODE = '55000', HINT = 'Inventory direct writers before enabling append serialization.';
    END IF;
END;
$$;

ALTER TABLE pii_vault.pii_access_audit_ledger
    ADD COLUMN previous_audit_id BIGINT,
    ADD COLUMN previous_chain_sequence BIGINT GENERATED ALWAYS AS
        (CASE WHEN chain_sequence > 1 THEN chain_sequence - 1 END) STORED,
    ADD CONSTRAINT pia_chain_genesis CHECK (
        chain_sequence > 0 AND (chain_sequence = 1) = (previous_audit_id IS NULL)
    ),
    ADD CONSTRAINT pia_chain_tenant_sequence UNIQUE (tenant_id, chain_sequence),
    ADD CONSTRAINT pia_chain_record UNIQUE (tenant_id, chain_sequence, audit_id),
    ADD CONSTRAINT pia_chain_predecessor FOREIGN KEY (tenant_id, previous_chain_sequence, previous_audit_id)
        REFERENCES pii_vault.pii_access_audit_ledger (tenant_id, chain_sequence, audit_id);

CREATE INDEX pia_chain_previous ON pii_vault.pii_access_audit_ledger
    (tenant_id, previous_chain_sequence, previous_audit_id) WHERE previous_audit_id IS NOT NULL;

-- These are structural links, not digests or an external anchor. The FK rejects
-- orphaning retained rows; privileged fixture cleanup can still remove a suffix.
-- Only the serialization token is stored here. The tip is the last surviving
-- ledger row, so rollback, conflict-skipped inserts, and privileged fixture
-- suffix cleanup never leave a pointer to an audit row that does not exist.
CREATE TABLE pii_vault.pii_audit_chain_serializers (
    tenant_id UUID PRIMARY KEY,
    last_writer xid8 NOT NULL DEFAULT pg_current_xact_id()
);
ALTER TABLE pii_vault.pii_audit_chain_serializers ENABLE ROW LEVEL SECURITY;
ALTER TABLE pii_vault.pii_audit_chain_serializers FORCE ROW LEVEL SECURITY;
CREATE POLICY rls_pii_audit_chain_serializers ON pii_vault.pii_audit_chain_serializers
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);
REVOKE ALL ON TABLE pii_vault.pii_audit_chain_serializers FROM PUBLIC;

CREATE FUNCTION pii_vault.assign_pii_audit_chain_link()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
-- Prefer the ordered chain index even when statistics still describe an
-- empty ledger and a bulk fixture insert is adding rows in this transaction.
SET enable_sort = off
AS $$
DECLARE
    v_tip_sequence BIGINT;
    v_tip_id BIGINT;
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF NEW.tenant_id IS DISTINCT FROM OLD.tenant_id
            OR NEW.audit_id IS DISTINCT FROM OLD.audit_id
            OR NEW.chain_sequence IS DISTINCT FROM OLD.chain_sequence
            OR NEW.previous_audit_id IS DISTINCT FROM OLD.previous_audit_id THEN
            RAISE EXCEPTION 'PII audit record identifiers and chain links cannot change' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
    END IF;

    IF NEW.chain_sequence IS NOT NULL OR NEW.previous_audit_id IS NOT NULL THEN
        RAISE EXCEPTION 'PII audit chain links are assigned by the ledger' USING ERRCODE = '23514';
    END IF;
    -- Deliberately write a new version once per transaction. Locking a stable
    -- row alone would let a stale REPEATABLE READ snapshot reuse the old tip.
    INSERT INTO pii_vault.pii_audit_chain_serializers (tenant_id) VALUES (NEW.tenant_id)
    ON CONFLICT (tenant_id) DO UPDATE SET last_writer = EXCLUDED.last_writer
    WHERE pii_audit_chain_serializers.last_writer <> EXCLUDED.last_writer;
    -- At READ COMMITTED this separate statement sees a writer that committed
    -- while the token update waited; higher isolation fails on a stale token.
    SELECT a.chain_sequence, a.audit_id INTO v_tip_sequence, v_tip_id
    FROM pii_vault.pii_access_audit_ledger a
    WHERE a.tenant_id = NEW.tenant_id
    ORDER BY a.chain_sequence DESC LIMIT 1;

    NEW.chain_sequence := COALESCE(v_tip_sequence, 0) + 1;
    NEW.previous_audit_id := v_tip_id;
    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION pii_vault.assign_pii_audit_chain_link() FROM PUBLIC;

-- An installation-specific default ACL must not silently expose the private
-- serializer or its functions to non-owners.
DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM pg_catalog.pg_class c CROSS JOIN LATERAL pg_catalog.aclexplode(c.relacl) AS acl
        WHERE c.oid = 'pii_vault.pii_audit_chain_serializers'::regclass AND acl.grantee <> c.relowner
    ) OR EXISTS (
        SELECT 1 FROM pg_catalog.pg_proc p CROSS JOIN LATERAL pg_catalog.aclexplode(p.proacl) AS acl
        WHERE p.oid = 'pii_vault.assign_pii_audit_chain_link()'::regprocedure AND acl.grantee <> p.proowner
    ) THEN
        RAISE EXCEPTION 'PII_AUDIT_CHAIN_CUTOVER: default ACL would expose private chain state'
            USING ERRCODE = '55000';
    END IF;
END;
$$;

CREATE TRIGGER assign_pii_audit_chain_link
    BEFORE INSERT ON pii_vault.pii_access_audit_ledger
    FOR EACH ROW EXECUTE FUNCTION pii_vault.assign_pii_audit_chain_link();

CREATE TRIGGER preserve_pii_audit_chain_link
    AFTER UPDATE OF tenant_id, audit_id, chain_sequence, previous_audit_id ON pii_vault.pii_access_audit_ledger
    FOR EACH ROW EXECUTE FUNCTION pii_vault.assign_pii_audit_chain_link();

-- Keep the fixture RPC's identity, definer, existing ACL and policy. Take the
-- tenant lock before the actor lock: an append-time-only lock would deadlock
-- with a transaction that already disclosed for actor A and next needs actor B.
CREATE OR REPLACE FUNCTION pii_vault.reveal_staff_contact(
    p_staff_id UUID,
    p_proposal_id UUID,
    p_purpose_code TEXT,
    p_jit_approval_id UUID DEFAULT NULL
)
RETURNS TABLE (
    staff_id UUID,
    decrypted_name TEXT,
    decrypted_phone TEXT,
    decrypted_email TEXT,
    remaining_15m_quota INT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_tenant_id UUID := NULLIF(current_setting('app.current_tenant_id', true), '')::uuid;
    v_operator_id UUID := NULLIF(current_setting('app.user_id', true), '')::uuid;
    v_role TEXT := NULLIF(current_setting('app.current_role', true), '');
    v_branch_id UUID := NULLIF(current_setting('app.branch_id', true), '')::uuid;
    v_role_code TEXT;
    v_authorization_id UUID;
    v_expires_at TIMESTAMPTZ;
    v_now TIMESTAMPTZ;
    v_recent_15m_count BIGINT;
    v_recent_24h_count BIGINT;
    v_contact pii_vault.staff_pii_identities%ROWTYPE;
BEGIN
    v_role_code := CASE v_role
        WHEN 'Operator' THEN 'tenant_operator'
        WHEN 'tenant_operator' THEN 'tenant_operator'
        WHEN 'BranchManager' THEN 'tenant_branch_manager'
        WHEN 'tenant_branch_manager' THEN 'tenant_branch_manager'
        WHEN 'ComplianceOfficer' THEN 'tenant_finance'
    END;
    IF v_tenant_id IS NULL OR v_operator_id IS NULL OR v_role_code IS NULL OR v_branch_id IS NULL THEN
        RAISE EXCEPTION 'PII_ACCESS_DENIED: Complete authorized principal and branch required'
            USING ERRCODE = '42501';
    END IF;
    IF p_purpose_code IS NULL OR p_purpose_code NOT IN ('candidate_offer_call', 'contract_issuance', 'emergency_safety') THEN
        RAISE EXCEPTION 'PII_CONTEXT_INVALID: Unsupported reveal purpose' USING ERRCODE = '23514';
    END IF;

    -- After waiting for the tenant/actor lock, the quota query must see newly committed reveals.
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'PII_CONTEXT_INVALID: Reveal requires READ COMMITTED' USING ERRCODE = '25000';
    END IF;
    INSERT INTO pii_vault.pii_audit_chain_serializers (tenant_id) VALUES (v_tenant_id)
    ON CONFLICT (tenant_id) DO UPDATE SET last_writer = EXCLUDED.last_writer
    WHERE pii_audit_chain_serializers.last_writer <> EXCLUDED.last_writer;
    PERFORM pg_advisory_xact_lock(hashtextextended(v_tenant_id::text || ':' || v_operator_id::text, 0));

    SELECT identity.* INTO v_contact
      FROM matching_core.match_proposals p
      JOIN matching_core.staff_profiles s ON s.tenant_id = p.tenant_id AND s.staff_id = p.staff_id
      JOIN matching_core.job_orders o ON o.tenant_id = p.tenant_id AND o.order_id = p.order_id
      JOIN pii_vault.staff_pii_identities identity ON identity.tenant_id = p.tenant_id AND identity.staff_id = p.staff_id
      JOIN saas_control.tenants t ON t.tenant_id = p.tenant_id AND t.status = 'active'
      JOIN saas_control.tenant_placements tp ON tp.tenant_id = t.tenant_id AND tp.isolation_mode = 'shared_rls'
      JOIN saas_control.tenant_user_roles r ON r.tenant_id = p.tenant_id AND r.user_id = v_operator_id
     WHERE p.tenant_id = v_tenant_id AND p.proposal_id = p_proposal_id AND p.staff_id = p_staff_id
       AND p.status IN ('proposed', 'shortlisted', 'offered', 'placed')
       AND v_branch_id = s.branch_id AND v_branch_id = o.branch_id AND v_branch_id = identity.branch_id
       AND r.is_active AND r.role_code = v_role_code AND v_branch_id = ANY(r.assigned_branch_ids)
     FOR SHARE OF p, s, o, identity, t, tp, r;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'PII_CONTEXT_INVALID: Shared tenant, active membership, branch, proposal and contact required'
            USING ERRCODE = '42501';
    END IF;

    v_now := clock_timestamp();
    SELECT a.authorization_id, a.expires_at INTO v_authorization_id, v_expires_at
      FROM pii_vault.staff_reveal_authorizations a
     WHERE a.tenant_id = v_tenant_id AND a.staff_id = p_staff_id AND a.proposal_id = p_proposal_id
       AND a.purpose_code = p_purpose_code AND a.revoked_at IS NULL
       AND a.valid_from <= v_now AND a.expires_at > v_now
       AND CASE WHEN v_role_code = 'tenant_operator' THEN a.kind = 'candidate_consent'
                ELSE a.kind = 'jit_approval' AND a.authorization_id = p_jit_approval_id
                     AND a.grantee_user_id = v_operator_id END
     ORDER BY a.valid_from DESC, a.authorization_id
     LIMIT 1
     FOR SHARE OF a;
    v_now := clock_timestamp();
    IF v_authorization_id IS NULL OR v_expires_at <= v_now THEN
        RAISE EXCEPTION 'PII_ACCESS_DENIED: Current proposal-scoped consent or JIT approval required'
            USING ERRCODE = '42501';
    END IF;

    SELECT COUNT(*) FILTER (WHERE revealed_at >= v_now - interval '15 minutes'), COUNT(*)
      INTO v_recent_15m_count, v_recent_24h_count
      FROM pii_vault.pii_access_audit_ledger
     WHERE tenant_id = v_tenant_id AND operator_id = v_operator_id
       AND revealed_at >= v_now - interval '24 hours';

    IF v_recent_15m_count >= 15 OR v_recent_24h_count >= 60 THEN
        RAISE EXCEPTION 'PII_RATE_LIMIT_EXCEEDED: Reveal quota exceeded' USING ERRCODE = '54000';
    END IF;

    INSERT INTO pii_vault.pii_access_audit_ledger (
        tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code,
        client_ip, revealed_at, authorization_id
    ) VALUES (
        v_tenant_id, v_operator_id, v_role, p_staff_id, p_proposal_id, p_purpose_code,
        COALESCE(inet_client_addr(), '127.0.0.1'::inet), v_now, v_authorization_id
    );

    RETURN QUERY SELECT v_contact.staff_id,
        convert_from(v_contact.legal_name_cipher, 'UTF8'),
        convert_from(v_contact.phone_cipher, 'UTF8'),
        convert_from(v_contact.email_cipher, 'UTF8'),
        (14 - v_recent_15m_count)::INT;
END;
$$;

COMMIT;
