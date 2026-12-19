\set ON_ERROR_STOP on
\setenv STAFFMATCH_RECOVERY_RECONCILIATION_FILE :recovery_reconciliation_file
\set oracle `jq -cse 'if length == 1 and (.[0] | type) == "object" then .[0] else error("expected recovery oracle object") end' -- "$STAFFMATCH_RECOVERY_RECONCILIATION_FILE"`
\setenv STAFFMATCH_RECOVERY_RECONCILIATION_FILE
\set tenant '75800000-0000-0000-0000-000000000001'
\set neighbor '75800000-0000-0000-0000-000000000002'
\set recovery '75810000-0000-0000-0000-000000000001'

BEGIN;
SELECT plan(23);

CREATE TEMP TABLE recovery_cases AS
SELECT * FROM jsonb_to_recordset(:'oracle'::jsonb -> 'documents')
    AS c(horizon_present boolean, horizon integer, blob integer, onelake integer, reason text);
CREATE TEMP TABLE recovery_admission_cases AS
SELECT c.*, md5('recovery-admission/' || "case" || '/' || (scope ->> 'tenant_id'))::uuid AS tenant_id
FROM jsonb_to_recordset(:'oracle'::jsonb -> 'admission')
    AS c("case" text, scope jsonb, blob jsonb, onelake jsonb, local_generation bigint, admitted boolean);
\unset oracle
SELECT is(count(DISTINCT (horizon_present, horizon, blob, onelake)), 54::bigint,
    'Lean exercises the complete presence and equality input grid')
FROM recovery_cases;
SELECT is(count(*), 0::bigint, 'SQL discrepancy classification agrees with all Lean cases')
FROM recovery_cases AS c
WHERE contract_finance.recovery_document_discrepancy(c.horizon_present,
        decode(lpad(c.horizon::text, 64, '0'), 'hex'),
        decode(lpad(c.blob::text, 64, '0'), 'hex'),
        decode(lpad(c.onelake::text, 64, '0'), 'hex'))
    IS DISTINCT FROM c.reason;

SELECT is(count(DISTINCT "case"), 15::bigint, 'All Lean admission cases are loaded')
FROM recovery_admission_cases;

INSERT INTO saas_control.tenants
    (tenant_id, tenant_slug, company_legal_name, dispatch_license_no, license_valid_until, plan_tier, status)
SELECT tenant_id, tenant_id::text, 'Synthetic recovery admission', 'Fixture', DATE '2099-01-01', 'standard', 'active'
FROM recovery_admission_cases;
INSERT INTO saas_control.tenant_placements (tenant_id, isolation_mode, horizondb_writer_host,
    horizondb_reader_host, horizondb_database_name, blob_account_url, blob_container_prefix,
    servicebus_namespace, keyvault_key_uri, entra_uami_client_id, placement_generation)
SELECT tenant_id, 'shared_rls', 'fixture.invalid', 'fixture.invalid', 'fixture', 'https://fixture.invalid', 'fixture',
    'fixture', 'https://fixture.invalid/fixture', tenant_id, local_generation
FROM recovery_admission_cases WHERE local_generation IS NOT NULL;

CREATE FUNCTION pg_temp.admission_inventory(p_case text, envelope jsonb)
RETURNS jsonb LANGUAGE sql AS $$
    SELECT jsonb_build_object('tenant_id', md5('recovery-admission/' || p_case || '/' || (envelope ->> 'tenant_id'))::uuid,
        'recovery_id', md5('recovery-admission/' || p_case || '/' || (envelope ->> 'recovery_id'))::uuid,
        'placement_generation', envelope -> 'generation', 'complete', envelope -> 'complete',
        'documents', CASE WHEN (envelope ->> 'validated')::boolean THEN '[]'::jsonb
            ELSE jsonb_build_array(jsonb_build_object('contract_id', '75820000-0000-0000-0000-000000000001',
                'fingerprint', 'invalid')) END);
$$;

CREATE FUNCTION pg_temp.observed_recovery_admission(c pg_temp.recovery_admission_cases)
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    PERFORM contract_finance.reconcile_recovered_contract_documents(c.tenant_id,
        md5('recovery-admission/' || c."case" || '/' || (c.scope ->> 'recovery_id'))::uuid,
        (c.scope ->> 'generation')::bigint,
        pg_temp.admission_inventory(c."case", c.blob), pg_temp.admission_inventory(c."case", c.onelake));
    RETURN true;
EXCEPTION WHEN invalid_parameter_value OR object_not_in_prerequisite_state THEN
    RETURN false;
END;
$$;
SELECT is(count(*), 0::bigint, 'The real recovery writer agrees with the Lean placement and inventory admission cases')
FROM recovery_admission_cases AS c
WHERE pg_temp.observed_recovery_admission(c) IS DISTINCT FROM c.admitted;

INSERT INTO saas_control.tenants
    (tenant_id, tenant_slug, company_legal_name, dispatch_license_no, license_valid_until, plan_tier, status)
SELECT id, id::text, 'Synthetic recovery tenant', 'Fixture', DATE '2099-01-01', 'standard', 'active'
FROM (VALUES (:'tenant'::uuid), (:'neighbor'::uuid)) AS tenants(id);
INSERT INTO saas_control.tenant_placements (tenant_id, isolation_mode, horizondb_writer_host,
    horizondb_reader_host, horizondb_database_name, blob_account_url, blob_container_prefix,
    servicebus_namespace, keyvault_key_uri, entra_uami_client_id)
SELECT id, 'shared_rls', 'fixture.invalid', 'fixture.invalid', 'fixture', 'https://fixture.invalid', 'fixture',
    'fixture', 'https://fixture.invalid/fixture', id
FROM (VALUES (:'tenant'::uuid), (:'neighbor'::uuid)) AS tenants(id);

CREATE TEMP TABLE recovery_test_documents AS
SELECT n, ('75820000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid AS contract_id,
    'https://fixture.invalid/contracts/' || n || '.pdf' AS uri,
    sha256(convert_to('synthetic fixture content ' || n, 'UTF8')) AS digest,
    expected AS reason
FROM (VALUES
    (1, NULL), (2, 'blob_mismatch'), (3, 'unverified_horizondb'),
    (4, 'missing_blob'), (5, 'missing_onelake'), (6, 'onelake_mismatch'),
    (7, 'missing_horizondb'), (8, NULL)
) AS docs(n, expected);
INSERT INTO contract_finance.individual_dispatch_contracts
    (tenant_id, contract_id, workplace_id, org_unit_id, order_id, statutory_16_items_json,
     start_date, end_date, hourly_bill_rate_yen, overtime_bill_rate_yen, contract_status,
     signed_document_blob_uri, signed_document_sha256)
SELECT :'tenant', contract_id, contract_id, contract_id, contract_id, '{}',
    DATE '2028-04-01', DATE '2028-04-02', 2000, 2500, CASE WHEN n = 8 THEN 'draft' ELSE 'active' END,
    CASE WHEN n <> 8 THEN uri END, CASE WHEN n NOT IN (3, 8) THEN digest END
FROM recovery_test_documents WHERE n <> 7;
INSERT INTO contract_finance.individual_dispatch_contracts
    (tenant_id, contract_id, workplace_id, org_unit_id, order_id, statutory_16_items_json,
     start_date, end_date, hourly_bill_rate_yen, overtime_bill_rate_yen, contract_status,
     signed_document_blob_uri, signed_document_sha256)
SELECT :'neighbor', contract_id, contract_id, contract_id, contract_id, '{}',
    DATE '2028-04-01', DATE '2028-04-02', 2000, 2500, 'active', uri, digest
FROM recovery_test_documents WHERE n = 1;

CREATE TEMP TABLE recovery_inputs AS
WITH envelopes AS (
    SELECT :'tenant'::uuid AS tenant_id, :'recovery'::uuid AS recovery_id,
        jsonb_build_object('tenant_id', :'tenant', 'recovery_id', :'recovery', 'placement_generation', 1,
                          'complete', true) AS envelope
)
SELECT tenant_id, recovery_id,
    envelope || jsonb_build_object('documents', (
        SELECT jsonb_agg(jsonb_build_object('contract_id', contract_id, 'fingerprint',
            encode(sha256(sha256(convert_to(uri, 'UTF8')) || CASE WHEN n = 2 THEN sha256(digest) ELSE digest END), 'hex'))
            ORDER BY n)
        FROM recovery_test_documents WHERE n NOT IN (4, 8))) AS blob,
    envelope || jsonb_build_object('documents', (
        SELECT jsonb_agg(jsonb_build_object('contract_id', contract_id, 'fingerprint',
            encode(sha256(sha256(convert_to(uri, 'UTF8')) || CASE WHEN n = 6 THEN sha256(digest) ELSE digest END), 'hex'))
            ORDER BY n)
        FROM recovery_test_documents WHERE n NOT IN (5, 8))) AS onelake
FROM envelopes;

CREATE FUNCTION pg_temp.run_recovery(p_blob jsonb, p_onelake jsonb, p_generation bigint DEFAULT 1)
RETURNS bigint LANGUAGE sql AS $$
    SELECT contract_finance.reconcile_recovered_contract_documents(tenant_id, recovery_id, p_generation, p_blob, p_onelake)
    FROM pg_temp.recovery_inputs;
$$;

SELECT throws_ok(
    $$UPDATE contract_finance.individual_dispatch_contracts
      SET signed_document_blob_uri = NULL WHERE signed_document_sha256 IS NOT NULL$$,
    '23514', NULL, 'Document digest cannot be bound to a missing signed reference');
SELECT ok(NOT has_function_privilege('staffmatch_fenced_runtime',
    'contract_finance.reconcile_recovered_contract_documents(uuid,uuid,bigint,jsonb,jsonb)', 'EXECUTE'),
    'The application runtime cannot reconcile restored contracts');
SELECT ok(relrowsecurity AND relforcerowsecurity,
    'Recovery evidence metadata is subject to FORCE RLS')
FROM pg_class WHERE oid = 'contract_finance.recovery_document_runs'::regclass;
SELECT throws_ok(
    $$SELECT pg_temp.run_recovery(jsonb_set(blob, '{tenant_id}', '"75800000-0000-0000-0000-000000000002"'), onelake)
      FROM recovery_inputs$$,
    '22023', NULL, 'A different-tenant inventory cannot authorize a clean result');
SELECT throws_ok(
    $$SELECT pg_temp.run_recovery(blob, jsonb_set(onelake, '{recovery_id}', '"75810000-0000-0000-0000-000000000002"'))
      FROM recovery_inputs$$,
    '22023', NULL, 'A different recovery cannot provide matching OneLake evidence');
SELECT throws_ok(
    $$SELECT pg_temp.run_recovery(blob, jsonb_set(onelake, '{complete}', 'false')) FROM recovery_inputs$$,
    '22023', NULL, 'An incomplete inventory is not an empty, clean source');
SELECT throws_ok(
    $$SELECT pg_temp.run_recovery(jsonb_set(blob, '{placement_generation}', '2'),
        jsonb_set(onelake, '{placement_generation}', '2'), 2) FROM recovery_inputs$$,
    '55000', NULL, 'Control Plane generation must match the restored HorizonDB placement');
SELECT throws_ok(
    $$SELECT pg_temp.run_recovery(blob || jsonb_build_object('documents',
        (blob -> 'documents') || (blob #> '{documents,0}')), onelake) FROM recovery_inputs$$,
    '22023', NULL, 'Ambiguous duplicate contract observations are rejected');
SELECT throws_ok(
    $$SELECT pg_temp.run_recovery(blob, jsonb_set(onelake, '{documents,0,fingerprint}', '"invalid"')) FROM recovery_inputs$$,
    '22023', NULL, 'Malformed fingerprints are rejected before quarantine');
SELECT throws_ok(
    $$SELECT pg_temp.run_recovery(blob || '{"extra":"unexpected source metadata"}', onelake) FROM recovery_inputs$$,
    '22023', NULL, 'Arbitrary source fields cannot be accepted as trusted evidence');
SELECT is(count(*), 0::bigint, 'Rejected recovery evidence leaves no partial quarantine')
FROM contract_finance.reconciliation_quarantine WHERE recovery_id = :'recovery';
SELECT is(pg_temp.run_recovery(blob, onelake), 6::bigint, 'Six discrepant contracts are quarantined')
FROM recovery_inputs;
SELECT results_eq(
    format($$SELECT contract_id, discrepancy_type FROM contract_finance.reconciliation_quarantine
             WHERE tenant_id = %L::uuid AND recovery_id = %L::uuid
               AND status = 'pending_review' AND horizondb_revision IS NULL
             ORDER BY contract_id$$, :'tenant', :'recovery'),
    $$SELECT contract_id, reason FROM recovery_test_documents WHERE reason IS NOT NULL ORDER BY contract_id$$,
    'One pending record per mismatch, excluding unsigned, matching, and neighboring contracts');
SELECT is(pg_temp.run_recovery(blob, onelake), 6::bigint, 'Retry returns the same count without duplicating rows')
FROM recovery_inputs;
SELECT is(pg_temp.run_recovery(jsonb_set(blob, '{documents}', (
        SELECT jsonb_agg(doc ORDER BY n DESC) FROM jsonb_array_elements(blob -> 'documents') WITH ORDINALITY AS d(doc, n))),
        onelake), 6::bigint, 'Inventory order does not alter the accepted recovery evidence')
FROM recovery_inputs;
SELECT throws_ok(
    $$SELECT pg_temp.run_recovery(jsonb_set(blob, '{documents,1,fingerprint}', to_jsonb(repeat('0', 64))), onelake)
      FROM recovery_inputs$$,
    '55000', NULL, 'Cannot replace the evidence for a completed recovery attempt');
SELECT is(count(*), 6::bigint, 'Retries do not duplicate quarantine or write records for a neighboring tenant')
FROM contract_finance.reconciliation_quarantine WHERE recovery_id = :'recovery';
UPDATE contract_finance.individual_dispatch_contracts
SET signed_document_sha256 = sha256(signed_document_sha256)
WHERE tenant_id = :'tenant' AND contract_id = (SELECT contract_id FROM recovery_test_documents WHERE n = 1);
SELECT throws_ok(
    $$SELECT pg_temp.run_recovery(blob, onelake) FROM recovery_inputs$$,
    '55000', NULL, 'A changed restored HorizonDB snapshot requires a new recovery attempt');
UPDATE contract_finance.individual_dispatch_contracts AS c
SET signed_document_sha256 = d.digest
FROM recovery_test_documents AS d
WHERE c.tenant_id = :'tenant' AND c.contract_id = d.contract_id AND d.n = 1;
UPDATE contract_finance.reconciliation_quarantine
SET status = 'resolved'
WHERE tenant_id = :'tenant' AND recovery_id = :'recovery' AND discrepancy_type = 'blob_mismatch';
SELECT is(pg_temp.run_recovery(blob, onelake), 5::bigint,
    'Retry reports the remaining pending count without reopening a resolved discrepancy')
FROM recovery_inputs;

SELECT * FROM finish();
ROLLBACK;
