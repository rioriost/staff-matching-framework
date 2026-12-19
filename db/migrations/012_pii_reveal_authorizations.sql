BEGIN;

CREATE TABLE pii_vault.staff_reveal_authorizations (
    tenant_id UUID NOT NULL REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    authorization_id UUID NOT NULL DEFAULT gen_random_uuid(),
    staff_id UUID NOT NULL,
    proposal_id UUID NOT NULL,
    purpose_code TEXT NOT NULL CHECK (purpose_code IN ('candidate_offer_call', 'contract_issuance', 'emergency_safety')),
    kind TEXT NOT NULL CHECK (kind IN ('candidate_consent', 'jit_approval')),
    grantee_user_id UUID,
    approved_by_user_id UUID,
    valid_from TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    expires_at TIMESTAMPTZ NOT NULL,
    revoked_at TIMESTAMPTZ,
    PRIMARY KEY (tenant_id, authorization_id),
    CHECK (isfinite(valid_from) AND isfinite(expires_at) AND valid_from < expires_at),
    CHECK (
        (kind = 'candidate_consent' AND grantee_user_id IS NULL AND approved_by_user_id IS NULL)
        OR (kind = 'jit_approval' AND grantee_user_id IS NOT NULL AND approved_by_user_id IS NOT NULL
            AND grantee_user_id <> approved_by_user_id)
    )
);

ALTER TABLE pii_vault.staff_reveal_authorizations ENABLE ROW LEVEL SECURITY;
ALTER TABLE pii_vault.staff_reveal_authorizations FORCE ROW LEVEL SECURITY;
CREATE POLICY rls_pii_reveal_authorizations ON pii_vault.staff_reveal_authorizations
    USING (tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid);
REVOKE ALL ON TABLE pii_vault.staff_reveal_authorizations FROM PUBLIC;

CREATE INDEX pia_active_consent_scope ON pii_vault.staff_reveal_authorizations
    (tenant_id, staff_id, proposal_id, purpose_code, valid_from DESC, authorization_id)
    WHERE kind = 'candidate_consent' AND revoked_at IS NULL;

ALTER TABLE pii_vault.pii_access_audit_ledger ADD COLUMN authorization_id UUID;
CREATE INDEX pia_reveal_quota_history ON pii_vault.pii_access_audit_ledger
    (tenant_id, operator_id, revealed_at);

ALTER POLICY rls_pii_identities ON pii_vault.staff_pii_identities
    USING (
        tenant_id = NULLIF(current_setting('app.current_tenant_id', true), '')::uuid
        AND NULLIF(current_setting('app.current_role', true), '') IN (
            'Operator', 'tenant_operator', 'BranchManager', 'tenant_branch_manager', 'ComplianceOfficer'
        )
    );

-- Replacing the signature also removes legacy EXECUTE grants.
DROP FUNCTION pii_vault.reveal_staff_contact(UUID, UUID, TEXT);
DROP FUNCTION pii_vault.aead_decrypt_text(BYTEA, UUID, INT);

CREATE FUNCTION pii_vault.reveal_staff_contact(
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

REVOKE ALL ON FUNCTION pii_vault.reveal_staff_contact(UUID, UUID, TEXT, UUID) FROM PUBLIC;
COMMENT ON FUNCTION pii_vault.reveal_staff_contact(UUID, UUID, TEXT, UUID) IS
    'Isolated PostgreSQL fixture only. Do not grant to runtime roles: the contact decoder is not authenticated decryption.';

COMMIT;
