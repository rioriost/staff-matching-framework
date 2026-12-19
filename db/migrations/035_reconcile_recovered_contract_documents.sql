BEGIN;

SET LOCAL search_path = pg_catalog, pg_temp;

ALTER TABLE contract_finance.individual_dispatch_contracts
    ADD COLUMN signed_document_sha256 bytea,
    ADD CONSTRAINT chk_signed_document_sha256 CHECK (
        signed_document_sha256 IS NULL
        OR (octet_length(signed_document_sha256) = 32
            AND signed_document_blob_uri IS NOT NULL
            AND octet_length(signed_document_blob_uri) > 0)
    );

CREATE TABLE contract_finance.recovery_document_runs (
    tenant_id uuid NOT NULL REFERENCES saas_control.tenants(tenant_id) ON DELETE CASCADE,
    recovery_id uuid NOT NULL,
    placement_generation bigint NOT NULL CHECK (placement_generation > 0),
    horizondb_inventory_sha256 bytea NOT NULL CHECK (octet_length(horizondb_inventory_sha256) = 32),
    blob_inventory_sha256 bytea NOT NULL CHECK (octet_length(blob_inventory_sha256) = 32),
    onelake_inventory_sha256 bytea NOT NULL CHECK (octet_length(onelake_inventory_sha256) = 32),
    PRIMARY KEY (tenant_id, recovery_id),
    UNIQUE (tenant_id, recovery_id, placement_generation)
);
ALTER TABLE contract_finance.recovery_document_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE contract_finance.recovery_document_runs FORCE ROW LEVEL SECURITY;

ALTER TABLE contract_finance.reconciliation_quarantine
    ALTER COLUMN horizondb_revision DROP NOT NULL,
    ADD COLUMN recovery_id uuid,
    ADD COLUMN placement_generation bigint,
    ADD COLUMN horizondb_fingerprint bytea CHECK (octet_length(horizondb_fingerprint) = 32),
    ADD COLUMN blob_fingerprint bytea CHECK (octet_length(blob_fingerprint) = 32),
    ADD COLUMN onelake_fingerprint bytea CHECK (octet_length(onelake_fingerprint) = 32),
    ADD CONSTRAINT chk_recovery_quarantine_evidence CHECK (
        (recovery_id IS NULL AND placement_generation IS NULL AND horizondb_revision IS NOT NULL
            AND horizondb_fingerprint IS NULL AND blob_fingerprint IS NULL AND onelake_fingerprint IS NULL)
        OR (recovery_id IS NOT NULL AND placement_generation IS NOT NULL AND placement_generation > 0
            AND horizondb_revision IS NULL AND blob_etag IS NULL AND fabric_mirror_lsn IS NULL
            AND discrepancy_type IN ('missing_horizondb', 'unverified_horizondb', 'missing_blob',
                                      'missing_onelake', 'blob_mismatch', 'onelake_mismatch'))
    ),
    ADD CONSTRAINT fk_recovery_quarantine_run FOREIGN KEY (tenant_id, recovery_id, placement_generation)
        REFERENCES contract_finance.recovery_document_runs (tenant_id, recovery_id, placement_generation);

CREATE UNIQUE INDEX reconciliation_quarantine_recovery_contract_idx
    ON contract_finance.reconciliation_quarantine (tenant_id, recovery_id, contract_id)
    WHERE recovery_id IS NOT NULL;

CREATE FUNCTION contract_finance.recovery_document_discrepancy(
    horizon_present boolean, horizon_fingerprint bytea, blob_fingerprint bytea, onelake_fingerprint bytea
) RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE SECURITY INVOKER SET search_path = pg_catalog, pg_temp AS $$
    SELECT CASE
        WHEN horizon_present IS NOT TRUE THEN
            CASE WHEN blob_fingerprint IS NOT NULL OR onelake_fingerprint IS NOT NULL THEN 'missing_horizondb' END
        WHEN horizon_fingerprint IS NULL THEN 'unverified_horizondb'
        WHEN blob_fingerprint IS NULL THEN 'missing_blob'
        WHEN onelake_fingerprint IS NULL THEN 'missing_onelake'
        WHEN horizon_fingerprint <> blob_fingerprint THEN 'blob_mismatch'
        WHEN horizon_fingerprint <> onelake_fingerprint THEN 'onelake_mismatch'
    END
$$;

CREATE FUNCTION contract_finance.reconcile_recovered_contract_documents(
    p_tenant uuid, p_recovery uuid, p_generation bigint, p_blob jsonb, p_onelake jsonb
) RETURNS bigint LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = pg_catalog, pg_temp SET row_security = off AS $$
DECLARE
    inventory jsonb;
    evidence_matches boolean;
    pending_count bigint;
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'Contract document reconciliation requires READ COMMITTED' USING ERRCODE = '55000';
    END IF;
    IF p_tenant IS NULL OR p_recovery IS NULL OR p_generation IS NULL OR p_generation < 1 THEN
        RAISE EXCEPTION 'Contract document reconciliation requires tenant, recovery and generation'
            USING ERRCODE = '22023';
    END IF;

    -- Complete inventories are operator attestations, not live service reads.
    FOREACH inventory IN ARRAY ARRAY[p_blob, p_onelake] LOOP
        IF jsonb_typeof(inventory) IS DISTINCT FROM 'object' THEN
            RAISE EXCEPTION 'A complete contract document inventory is required' USING ERRCODE = '22023';
        END IF;
        IF inventory - ARRAY['tenant_id', 'recovery_id', 'placement_generation', 'complete', 'documents'] <> '{}'::jsonb
           OR jsonb_typeof(inventory -> 'tenant_id') IS DISTINCT FROM 'string'
           OR jsonb_typeof(inventory -> 'recovery_id') IS DISTINCT FROM 'string'
           OR jsonb_typeof(inventory -> 'placement_generation') IS DISTINCT FROM 'number'
           OR inventory ->> 'placement_generation' IS DISTINCT FROM p_generation::text
           OR inventory -> 'complete' IS DISTINCT FROM 'true'::jsonb
           OR jsonb_typeof(inventory -> 'documents') IS DISTINCT FROM 'array'
           OR pg_input_is_valid(inventory ->> 'tenant_id', 'uuid') IS NOT TRUE
           OR pg_input_is_valid(inventory ->> 'recovery_id', 'uuid') IS NOT TRUE THEN
            RAISE EXCEPTION 'Invalid contract document inventory envelope' USING ERRCODE = '22023';
        END IF;
        IF (inventory ->> 'tenant_id')::uuid <> p_tenant OR (inventory ->> 'recovery_id')::uuid <> p_recovery THEN
            RAISE EXCEPTION 'Contract document inventory is outside the requested recovery scope' USING ERRCODE = '22023';
        END IF;
        IF EXISTS (
            SELECT FROM jsonb_array_elements(inventory -> 'documents') AS d(doc)
            WHERE CASE WHEN jsonb_typeof(doc) = 'object' THEN
                doc - ARRAY['contract_id', 'fingerprint'] <> '{}'::jsonb
                OR jsonb_typeof(doc -> 'contract_id') IS DISTINCT FROM 'string'
                OR pg_input_is_valid(doc ->> 'contract_id', 'uuid') IS NOT TRUE
                OR jsonb_typeof(doc -> 'fingerprint') IS DISTINCT FROM 'string'
                OR (doc ->> 'fingerprint') COLLATE "C" !~ '^[0-9a-f]{64}$'
            ELSE true END
        ) THEN
            RAISE EXCEPTION 'Invalid contract document inventory entry' USING ERRCODE = '22023';
        END IF;
        IF EXISTS (
            SELECT FROM jsonb_array_elements(inventory -> 'documents') AS d(doc)
            GROUP BY (doc ->> 'contract_id')::uuid HAVING count(*) > 1
        ) THEN
            RAISE EXCEPTION 'Duplicate contract identity in document inventory' USING ERRCODE = '22023';
        END IF;
    END LOOP;

    PERFORM 1 FROM saas_control.tenant_placements p
    WHERE p.tenant_id = p_tenant AND p.placement_generation = p_generation
    FOR SHARE OF p;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Contract document recovery placement is missing or stale' USING ERRCODE = '55000';
    END IF;

    -- Freeze Horizon inserts, updates and deletes and serialize reconciliations.
    -- The inventory uses a fresh READ COMMITTED snapshot after the locks.
    LOCK TABLE contract_finance.individual_dispatch_contracts IN SHARE ROW EXCLUSIVE MODE;

    WITH horizon AS MATERIALIZED (
        SELECT c.contract_id,
            sha256(sha256(convert_to(c.signed_document_blob_uri, 'UTF8')) || c.signed_document_sha256) AS fingerprint
        FROM contract_finance.individual_dispatch_contracts c
        WHERE c.tenant_id = p_tenant
          AND (c.signed_document_blob_uri IS NOT NULL OR c.signed_document_sha256 IS NOT NULL)
    ), blob AS MATERIALIZED (
        SELECT (doc ->> 'contract_id')::uuid AS contract_id, decode(doc ->> 'fingerprint', 'hex') AS fingerprint
        FROM jsonb_array_elements(p_blob -> 'documents') AS d(doc)
    ), onelake AS MATERIALIZED (
        SELECT (doc ->> 'contract_id')::uuid AS contract_id, decode(doc ->> 'fingerprint', 'hex') AS fingerprint
        FROM jsonb_array_elements(p_onelake -> 'documents') AS d(doc)
    ), evidence AS (
        -- Fixed-size, UUID-ordered entry hashes make evidence independent of
        -- input order while distinguishing a present but unverified Horizon row.
        SELECT
            (SELECT sha256(coalesce(string_agg(sha256(uuid_send(contract_id) || coalesce(fingerprint, '\x'::bytea)),
                                '\x'::bytea ORDER BY contract_id), '\x'::bytea)) FROM horizon) AS horizon_sha256,
            (SELECT sha256(coalesce(string_agg(sha256(uuid_send(contract_id) || fingerprint),
                                '\x'::bytea ORDER BY contract_id), '\x'::bytea)) FROM blob) AS blob_sha256,
            (SELECT sha256(coalesce(string_agg(sha256(uuid_send(contract_id) || fingerprint),
                                '\x'::bytea ORDER BY contract_id), '\x'::bytea)) FROM onelake) AS onelake_sha256
    ), first_run AS (
        INSERT INTO contract_finance.recovery_document_runs (
            tenant_id, recovery_id, placement_generation, horizondb_inventory_sha256,
            blob_inventory_sha256, onelake_inventory_sha256
        )
        SELECT p_tenant, p_recovery, p_generation, e.horizon_sha256, e.blob_sha256, e.onelake_sha256
        FROM evidence e
        ON CONFLICT (tenant_id, recovery_id) DO NOTHING
        RETURNING 1
    ), anomalies AS (
        INSERT INTO contract_finance.reconciliation_quarantine (
            tenant_id, recovery_id, placement_generation, contract_id, discrepancy_type,
            horizondb_fingerprint, blob_fingerprint, onelake_fingerprint
        )
        SELECT p_tenant, p_recovery, p_generation, observed.contract_id, observed.reason,
            observed.horizon_fingerprint, observed.blob_fingerprint, observed.onelake_fingerprint
        FROM first_run CROSS JOIN (
            SELECT contract_id, h.fingerprint AS horizon_fingerprint, b.fingerprint AS blob_fingerprint,
                o.fingerprint AS onelake_fingerprint, contract_finance.recovery_document_discrepancy(
                    h.contract_id IS NOT NULL, h.fingerprint, b.fingerprint, o.fingerprint
                ) AS reason
            FROM horizon h FULL JOIN blob b USING (contract_id) FULL JOIN onelake o USING (contract_id)
        ) AS observed
        WHERE observed.reason IS NOT NULL
    )
    SELECT EXISTS (SELECT FROM first_run) OR EXISTS (
        SELECT FROM contract_finance.recovery_document_runs r
        WHERE r.tenant_id = p_tenant AND r.recovery_id = p_recovery AND r.placement_generation = p_generation
          AND r.horizondb_inventory_sha256 = e.horizon_sha256
          AND r.blob_inventory_sha256 = e.blob_sha256 AND r.onelake_inventory_sha256 = e.onelake_sha256
    )
    INTO evidence_matches FROM evidence e;
    IF NOT evidence_matches THEN
        RAISE EXCEPTION 'Contract document recovery ID is already bound to different evidence'
            USING ERRCODE = '55000';
    END IF;

    -- An exact replay never replaces evidence or reopens a reviewed anomaly.
    SELECT count(*) INTO pending_count FROM contract_finance.reconciliation_quarantine q
    WHERE q.tenant_id = p_tenant AND q.recovery_id = p_recovery AND q.status = 'pending_review';
    RETURN pending_count;
END;
$$;

REVOKE ALL ON contract_finance.recovery_document_runs FROM PUBLIC;
REVOKE ALL ON FUNCTION contract_finance.recovery_document_discrepancy(boolean, bytea, bytea, bytea),
    contract_finance.reconcile_recovered_contract_documents(uuid, uuid, bigint, jsonb, jsonb) FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (
        SELECT FROM pg_class c CROSS JOIN LATERAL aclexplode(c.relacl) acl
        WHERE c.oid = 'contract_finance.recovery_document_runs'::regclass AND acl.grantee <> c.relowner
        UNION ALL
        SELECT FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) acl
        WHERE p.oid IN ('contract_finance.recovery_document_discrepancy(boolean,bytea,bytea,bytea)'::regprocedure,
                        'contract_finance.reconcile_recovered_contract_documents(uuid,uuid,bigint,jsonb,jsonb)'::regprocedure)
          AND acl.grantee <> p.proowner
    ) THEN
        RAISE EXCEPTION 'Default ACL exposes private contract document recovery' USING ERRCODE = '55000';
    END IF;
END;
$$;

COMMIT;
