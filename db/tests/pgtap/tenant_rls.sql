\set tenant_a 'a1000000-0000-0000-0000-000000000001'
\set tenant_b 'b2000000-0000-0000-0000-000000000002'
\set actor '00000000-0000-0000-0000-000000000099'

BEGIN;
SELECT plan(482);

-- Each fixture uses $1 for its tenant and $2 for its tenant-specific row ID.
CREATE TEMP TABLE rls_cases (
    sequence integer GENERATED ALWAYS AS IDENTITY,
    schema_name name,
    table_name name,
    policy_name name,
    insert_clause text
);
INSERT INTO rls_cases (schema_name, table_name, policy_name, insert_clause) VALUES
    ('public', 'staff_profiles', 'tenant_isolation_staff_profiles',
     $sql$(tenant_id, staff_id, display_code, masked_name, masked_phone, prefecture_code, municipality_code,
            nearest_station_code, job_category_code, hourly_wage_expectation)
           VALUES ($1, $2, 'TAP', 'masked', '***', '13', '13101', 'ST-TOKYO', 'ISCO-2512', 1500)$sql$),
    ('public', 'staff_pii_vault', 'tenant_isolation_staff_pii_vault',
     $sql$(tenant_id, staff_id, encrypted_full_name, encrypted_phone, encrypted_email, encrypted_address, dek_key_vault_version)
           VALUES ($1, $2, '\x01', '\x01', '\x01', '\x01', 'tap')$sql$),
    ('public', 'pii_jit_tickets', 'tenant_isolation_pii_jit_tickets',
     $sql$(tenant_id, ticket_id, approver_id, grantee_operator_id, purpose, expires_at)
           VALUES ($1, $2::text, 'compliance', 'operator', 'tap', now() + interval '1 hour')$sql$),
    ('public', 'pii_velocity_buckets', 'tenant_isolation_pii_velocity_buckets',
     $sql$(tenant_id, operator_id, window_hour) VALUES ($1, $2::text, now())$sql$),
    ('public', 'pii_audit_ledger', 'tenant_isolation_pii_audit_ledger',
     $sql$(tenant_id, operator_id, operator_role, staff_id, action, prev_hash, entry_hash)
           VALUES ($1, 'operator', 'Operator', $2, 'reveal', 'previous', 'entry')$sql$),
    ('public', 'job_orders', 'tenant_isolation_job_orders',
     $sql$(tenant_id, job_id, client_company_name, title, prefecture_code, municipality_code,
            nearest_station_code, job_category_code, offered_hourly_wage)
           VALUES ($1, $2, 'Fixture client', 'Fixture job', '13', '13101', 'ST-TOKYO', 'ISCO-2512', 1500)$sql$),
    ('public', 'operator_weight_profiles', 'tenant_isolation_operator_weight_profiles',
     $sql$(tenant_id, operator_id) VALUES ($1, $2::text)$sql$),
    ('public', 'matching_evaluations', 'tenant_isolation_matching_evaluations',
     $sql$(tenant_id, operator_id, staff_id, job_id, is_valid, previous_score_bp, updated_score_bp)
           VALUES ($1, 'operator', $2, $2, true, 8000, 8500)$sql$),
    ('public', 'tenant_wasm_plugins', 'tenant_isolation_wasm_plugins',
     $sql$(tenant_id, plugin_id, plugin_name, version, hook_point, cosign_signature_sha256)
           VALUES ($1, $2::text, 'Fixture plugin', '1', 'both', 'fixture')$sql$),
    ('public', 'placement_contracts', 'tenant_isolation_placement_contracts',
     $sql$(tenant_id, staff_id, job_id, operator_id, billing_hourly_rate_yen, payout_hourly_wage_yen, margin_rate_bp, start_date, end_date)
           VALUES ($1, $2, $2, 'operator', 2000, 1500, 2500, current_date, current_date + 31)$sql$),
    ('contract_finance', 'client_workplaces', 'rls_client_workplaces',
     $sql$(tenant_id, workplace_id, client_company_id, workplace_name, municipality_cd, office_conflict_date)
           VALUES ($1, $2, $2, 'Fixture workplace', '13101', current_date + 365)$sql$),
    ('contract_finance', 'staff_org_unit_tenures', 'rls_staff_org_unit_tenures',
     $sql$(tenant_id, staff_id, workplace_id, org_unit_id, org_unit_name, first_dispatch_start_date, individual_conflict_date)
           VALUES ($1, $2, $2, $2, 'Fixture unit', current_date, current_date + 365)$sql$),
    ('contract_finance', 'individual_dispatch_contracts', 'rls_individual_dispatch_contracts',
     $sql$(tenant_id, workplace_id, org_unit_id, order_id, statutory_16_items_json, start_date, end_date,
            hourly_bill_rate_yen, overtime_bill_rate_yen, contract_status)
           VALUES ($1, $2, $2, $2, '{}', current_date, current_date + 31, 2000, 2500, 'draft')$sql$),
    ('contract_finance', 'employment_contracts', 'rls_employment_contracts',
     $sql$(tenant_id, dispatch_contract_id, staff_id, employment_type, hourly_pay_rate_yen, overtime_pay_rate_yen,
            late_night_pay_rate_yen, holiday_pay_rate_yen, working_conditions_json)
           VALUES ($1, $2, $2, 'fixed_term_dispatch', 1500, 1875, 1875, 2025, '{}')$sql$),
    ('contract_finance', 'ar_receivable_ledger', 'rls_ar_receivable_ledger',
     $sql$(tenant_id, workplace_id, billing_year_month, qualified_invoice_no, subtotal_excl_tax_yen,
            consumption_tax_10pct_yen, total_billed_yen, due_date, status)
           VALUES ($1, $2, '2026-10', 'fixture', 1000, 100, 1100, current_date + 30, 'invoiced')$sql$),
    ('contract_finance', 'ap_payroll_obligations', 'rls_ap_payroll_obligations',
     $sql$(tenant_id, staff_id, work_year_month, gross_wage_yen, withholding_income_tax_yen, social_insurance_staff_yen,
            social_insurance_employer_yen, net_payable_to_staff_yen, pay_due_date, status)
           VALUES ($1, $2, '2026-10', 1000, 100, 100, 100, 800, current_date + 30, 'accrued')$sql$),
    ('contract_finance', 'reconciliation_quarantine', 'rls_reconciliation_quarantine',
     $sql$(tenant_id, contract_id, discrepancy_type, horizondb_revision)
           VALUES ($1, $2, 'fixture', 1)$sql$),
    ('matching_core', 'staff_profiles', 'rls_mc_staff_profiles',
     $sql$(tenant_id, staff_id, branch_id, display_code, masked_name, nearest_station_cd, desired_min_wage)
           VALUES ($1, $2, $2, 'TAP', 'masked', 'ST-TOKYO', 1500)$sql$),
    ('contract_finance', 'staff_indefinite_employment_verifications', 'rls_indefinite_employment_verifications',
     $sql$(tenant_id, branch_id, staff_id, workplace_id, org_unit_id, evidence_id, valid_from, expires_on)
           VALUES ($1, $2, $2, $2, $2, gen_random_uuid(), current_date, current_date + 365)$sql$),
    ('matching_core', 'job_orders', 'rls_mc_job_orders',
     $sql$(tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title, work_station_cd, occupation_cd,
            min_pay_rate, max_pay_rate, bill_rate, start_date, end_date, contract_days)
           VALUES ($1, $2, $2, $2, $2, 'TAP', 'Fixture job', 'ST-TOKYO', 'ISCO-2512',
                   1500, 1600, 2000, current_date, current_date + 31, 32)$sql$),
    ('matching_core', 'job_order_ai_staging', 'rls_mc_job_order_ai_staging',
     $sql$(tenant_id, order_id, source_revision, extracted_json, embedding_vec)
           VALUES ($1, $2, 1, '{}', ARRAY[1.0])$sql$),
    ('matching_core', 'staff_ai_staging', 'rls_mc_staff_ai_staging',
     $sql$(tenant_id, staff_id, source_revision, extracted_json, embedding_vec)
           VALUES ($1, $2, 1, '{}', ARRAY[1.0])$sql$),
    ('matching_core', 'match_proposals', 'rls_mc_match_proposals',
     $sql$(tenant_id, proposal_id, order_id, staff_id, base_score_bp, final_score_bp)
           VALUES ($1, $2, $2, $2, 8000, 8500)$sql$),
    ('matching_core', 'candidate_score_snapshots', 'candidate_snapshot_tenant',
     $sql$(tenant_id, snapshot_id, branch_id, order_id, order_revision,
           staff_id, staff_revision, operator_id, model_version, score_bp, observations, hybrid_rrf_score)
           VALUES ($1, $2, $2, $2, 1, $2, 1, $2, 'dispatch-rrf-graph-v1', 5000, ARRAY[0.5, 1.2, 0.5, 0.5, 0.5], 0.02)$sql$),
    ('matching_core', 'candidate_evaluations', 'candidate_evaluation_tenant',
     $sql$(tenant_id, snapshot_id, verdict, reason_code) VALUES ($1, $2, 'ACCEPT', 'SKILL_FIT')$sql$),
    ('matching_core', 'durable_workflow_instances', 'rls_mc_durable_workflows',
     $sql$(tenant_id, order_id, staff_id, proposal_id, current_step)
           VALUES ($1, $2, $2, $2, 'step1_candidate_extracted')$sql$),
    ('pii_vault', 'staff_pii_identities', 'rls_pii_identities',
     $sql$(tenant_id, staff_id, branch_id, legal_name_cipher, kana_name_cipher, birth_date_cipher,
            full_address_cipher, phone_cipher, email_cipher)
           VALUES ($1, $2, $2, '\x01', '\x01', '\x01', '\x01', '\x01', '\x01')$sql$),
    ('pii_vault', 'pii_audit_chain_serializers', 'rls_pii_audit_chain_serializers',
     $sql$(tenant_id) VALUES ($1)$sql$),
    ('pii_vault', 'pii_access_audit_ledger', 'rls_pii_audit_ledger',
     $sql$(tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code)
           VALUES ($1, $2, 'Operator', $2, $2, 'candidate_offer_call')$sql$),
    ('pii_vault', 'staff_reveal_authorizations', 'rls_pii_reveal_authorizations',
     $sql$(tenant_id, staff_id, proposal_id, purpose_code, kind, expires_at)
           VALUES ($1, $2, $2, 'candidate_offer_call', 'candidate_consent', clock_timestamp() + interval '1 hour')$sql$);

-- Control-plane tables are infrastructure metadata, not covered by these data-plane policies.
SELECT set_eq(
    $$SELECT n.nspname, c.relname
      FROM pg_class c
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE c.relkind IN ('r', 'p')
        AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
        AND (
            n.nspname IN ('matching_core', 'contract_finance', 'pii_vault')
            OR EXISTS (
                SELECT 1 FROM pg_attribute a
                WHERE a.attrelid = c.oid AND a.attname = 'tenant_id' AND NOT a.attisdropped
            )
        )
        AND (n.nspname, c.relname) NOT IN (
            ('public', 'saas_tenants'), ('public', 'saas_tenant_subscriptions'), ('public', 'saas_deployment_stack_events'),
            ('saas_control', 'tenants'), ('saas_control', 'tenant_placements'), ('saas_control', 'tenant_user_roles'),
            ('saas_control', 'placement_generation_history'), ('saas_control', 'stamp_cutover_plans')
        )$$,
    $$SELECT schema_name, table_name FROM rls_cases
      UNION ALL SELECT 'contract_finance'::name, 'recovery_document_runs'::name$$,
    'Every tenant data-plane table has a tenant-scoped or default-deny RLS test case'
);

SELECT ok(relrowsecurity AND relforcerowsecurity, 'Recovery run evidence enforces FORCE RLS')
FROM pg_class WHERE oid = 'contract_finance.recovery_document_runs'::regclass;
SELECT policies_are('contract_finance', 'recovery_document_runs', ARRAY[]::name[],
    'Recovery run evidence is default-deny, not visible even to the owning tenant');

CREATE TEMP VIEW rls_tests AS
SELECT *, format('%I.%I', schema_name, table_name) AS relation,
       format('INSERT INTO %I.%I %s', schema_name, table_name, insert_clause) AS insert_sql
FROM rls_cases;

SELECT ok(c.relrowsecurity AND c.relforcerowsecurity, t.relation || ': RLS is enabled and forced')
FROM rls_tests t LEFT JOIN pg_class c ON c.oid = to_regclass(t.relation) ORDER BY t.sequence;
SELECT policies_are(schema_name, table_name,
    CASE WHEN relation IN (
        'matching_core.job_orders', 'matching_core.staff_profiles', 'matching_core.job_order_ai_staging',
        'matching_core.staff_ai_staging', 'contract_finance.client_workplaces',
        'contract_finance.staff_org_unit_tenures', 'contract_finance.staff_indefinite_employment_verifications'
    ) THEN ARRAY[policy_name, 'shared_placement_generation'::name] ELSE ARRAY[policy_name] END,
    relation || ': only the expected policies exist')
FROM rls_tests ORDER BY sequence;
SELECT policy_cmd_is(schema_name, table_name, policy_name, 'ALL', relation || ': policy applies to all commands')
FROM rls_tests ORDER BY sequence;
SELECT ok(p.polroles = ARRAY[0::oid], t.relation || ': policy applies to PUBLIC')
FROM rls_tests t LEFT JOIN pg_policy p ON p.polrelid = to_regclass(t.relation) AND p.polname = t.policy_name
ORDER BY t.sequence;

INSERT INTO public.saas_tenants (tenant_id, tenant_slug, tenant_name, isolation_mode, deployment_stack, storage_container, key_vault_key_uri)
SELECT id, id::text, 'TAP tenant', 'SharedPoolRls', 'fixture', 'fixture', 'fixture'
FROM (VALUES (:'tenant_a'::uuid), (:'tenant_b'::uuid)) AS tenants(id);
INSERT INTO saas_control.tenants (tenant_id, tenant_slug, company_legal_name, dispatch_license_no, license_valid_until, plan_tier, status)
SELECT id, id::text, 'TAP tenant', 'fixture', current_date + 365, 'standard', 'active'
FROM (VALUES (:'tenant_a'::uuid), (:'tenant_b'::uuid)) AS tenants(id);
INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code, assigned_branch_ids)
SELECT id, :'actor', :'actor', 'tenant_operator', ARRAY[id]
FROM (VALUES (:'tenant_a'::uuid), (:'tenant_b'::uuid)) AS tenants(id);
INSERT INTO contract_finance.recovery_document_runs
    (tenant_id, recovery_id, placement_generation, horizondb_inventory_sha256, blob_inventory_sha256, onelake_inventory_sha256)
SELECT id, id, 1, sha256('fixture'::bytea), sha256('fixture'::bytea), sha256('fixture'::bytea)
FROM (VALUES (:'tenant_a'::uuid), (:'tenant_b'::uuid)) AS tenants(id);

CREATE ROLE staffmatch_pgtap_rls NOLOGIN NOSUPERUSER NOBYPASSRLS;
GRANT USAGE ON SCHEMA public, matching_core, contract_finance, pii_vault, saas_control TO staffmatch_pgtap_rls;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public, matching_core, contract_finance, pii_vault TO staffmatch_pgtap_rls;
GRANT SELECT ON saas_control.tenant_user_roles TO staffmatch_pgtap_rls;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA public, pii_vault TO staffmatch_pgtap_rls;
GRANT SELECT ON rls_tests TO staffmatch_pgtap_rls;
GRANT EXECUTE ON FUNCTION matching_core.approve_ai_staging(
    text, uuid, uuid, bigint, jsonb, double precision[], double precision, text
) TO staffmatch_pgtap_rls;
-- The synthetic direct writer still exercises the audit ledger's tenant policy.
GRANT EXECUTE ON FUNCTION pii_vault.audit_payload_hash(pii_vault.pii_access_audit_ledger),
    pii_vault.audit_link_hash(pii_vault.pii_access_audit_ledger) TO staffmatch_pgtap_rls;

CREATE FUNCTION pg_temp.affected_rows(statement text, tenant uuid DEFAULT NULL, row_id uuid DEFAULT NULL)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    affected bigint;
BEGIN
    EXECUTE statement USING tenant, row_id;
    GET DIAGNOSTICS affected = ROW_COUNT;
    RETURN affected;
END;
$$;

SET LOCAL ROLE staffmatch_pgtap_rls;
SET LOCAL app."current_role" = 'Operator';
SET LOCAL app.user_id = :'actor';
SET LOCAL app.current_tenant_id = :'tenant_a';
SELECT is_empty('SELECT tenant_id FROM contract_finance.recovery_document_runs',
    'Default-deny hides all recovery evidence even when the role has SELECT');
SELECT throws_ok(
    format($$INSERT INTO contract_finance.recovery_document_runs
        (tenant_id, recovery_id, placement_generation, horizondb_inventory_sha256, blob_inventory_sha256, onelake_inventory_sha256)
        VALUES (%L, gen_random_uuid(), 1, sha256('fixture'::bytea), sha256('fixture'::bytea), sha256('fixture'::bytea))$$,
        :'tenant_a'),
    '42501', NULL, 'Default-deny blocks recovery evidence INSERT even in the current tenant');
SELECT is(pg_temp.affected_rows('UPDATE contract_finance.recovery_document_runs SET placement_generation = 2'),
    0::bigint, 'Default-deny hides all recovery evidence from UPDATE');
SELECT is(pg_temp.affected_rows('DELETE FROM contract_finance.recovery_document_runs'),
    0::bigint, 'Default-deny hides all recovery evidence from DELETE');
SELECT is(pg_temp.affected_rows(insert_sql, :'tenant_a', :'tenant_a'), 1::bigint, relation || ': tenant A inserts its own row')
FROM rls_tests ORDER BY sequence;
SET LOCAL app.current_tenant_id = :'tenant_b';
SELECT is(pg_temp.affected_rows(insert_sql, :'tenant_b', :'tenant_b'), 1::bigint, relation || ': tenant B inserts its own row')
FROM rls_tests ORDER BY sequence;
SELECT results_eq(format('SELECT tenant_id FROM %s', relation), ARRAY[:'tenant_b'::uuid],
                  relation || ': tenant B sees its own row and no others')
FROM rls_tests ORDER BY sequence;

SET LOCAL app.current_tenant_id = :'tenant_a';
SELECT results_eq(format('SELECT tenant_id FROM %s', relation), ARRAY[:'tenant_a'::uuid],
                  relation || ': tenant A sees its own row and no others')
FROM rls_tests ORDER BY sequence;
SELECT throws_ok(
    format('SELECT matching_core.approve_ai_staging(''staff'', %L, %L, 1, ''{}''::jsonb,
               ARRAY[1.0]::double precision[], 0.95, ''human_approved'')', :'tenant_b', :'tenant_b'),
    'P0002', NULL, 'Staging approval cannot see or update another tenant through the function'
);
SELECT lives_ok(
    format('SELECT matching_core.approve_ai_staging(''staff'', %L, %L, 1, ''{}''::jsonb,
               ARRAY[1.0]::double precision[], 0.95, ''human_approved'')', :'tenant_a', :'tenant_a'),
    'A restricted reviewer can approve an exact artifact in its own tenant'
);
SELECT results_eq(
    'SELECT tenant_id FROM matching_core.v_published_staff_ai',
    ARRAY[:'tenant_a'::uuid], 'Only the approved own-tenant artifact is visible'
);
SELECT CASE WHEN relation IN ('matching_core.candidate_score_snapshots', 'matching_core.candidate_evaluations') THEN
           throws_ok(format('UPDATE %s SET tenant_id = tenant_id WHERE tenant_id = %L', relation, :'tenant_a'),
                     '23514', NULL, relation || ': own-tenant evidence is immutable')
       ELSE is(pg_temp.affected_rows(format('UPDATE %s SET tenant_id = tenant_id WHERE tenant_id = $1', relation), :'tenant_a'),
               1::bigint, relation || ': tenant A can update its own row')
       END
FROM rls_tests ORDER BY sequence;
SELECT is(pg_temp.affected_rows(format('UPDATE %s SET tenant_id = tenant_id WHERE tenant_id = $1', relation), :'tenant_b'),
          0::bigint, relation || ': tenant A cannot update tenant B rows')
FROM rls_tests ORDER BY sequence;
SELECT is(pg_temp.affected_rows(format('DELETE FROM %s WHERE tenant_id = $1', relation), :'tenant_b'),
          0::bigint, relation || ': tenant A cannot delete tenant B rows')
FROM rls_tests ORDER BY sequence;
SELECT throws_ok(
    format('UPDATE %s SET tenant_id = %L WHERE tenant_id = %L', relation, :'tenant_b', :'tenant_a'),
    CASE WHEN relation IN ('pii_vault.pii_access_audit_ledger', 'pii_vault.pii_audit_chain_serializers',
                           'matching_core.candidate_score_snapshots', 'matching_core.candidate_evaluations')
        THEN '23514' ELSE '42501' END,
    NULL, relation || ': moving an A row to tenant B is blocked'
) FROM rls_tests ORDER BY sequence;
SELECT throws_ok(
    format('SELECT pg_temp.affected_rows(%L, %L, %L)', insert_sql, :'tenant_b', :'tenant_b'),
    '42501', NULL, relation || ': WITH CHECK blocks tenant A inserting into tenant B'
) FROM rls_tests ORDER BY sequence;

RESET app.current_tenant_id;
SELECT is_empty(format('SELECT 1 FROM %s', relation), relation || ': no tenant context sees no rows')
FROM rls_tests ORDER BY sequence;

SET LOCAL app.current_tenant_id = :'tenant_a';
SET LOCAL app."current_role" = 'SecurityAdmin';
SELECT is_empty('SELECT 1 FROM public.staff_pii_vault', 'SecurityAdmin cannot read legacy PII');
SELECT is_empty('SELECT 1 FROM pii_vault.staff_pii_identities', 'SecurityAdmin cannot read PII identities');
SET LOCAL app."current_role" = 'FabricAnalyticsReader';
SELECT is_empty('SELECT 1 FROM public.staff_pii_vault', 'FabricAnalyticsReader cannot read legacy PII');
SELECT is_empty('SELECT 1 FROM pii_vault.staff_pii_identities', 'FabricAnalyticsReader cannot read PII identities');
SET LOCAL app."current_role" = 'Viewer';
SELECT is_empty('SELECT 1 FROM public.staff_pii_vault', 'Viewer cannot read legacy PII');
SELECT is_empty('SELECT 1 FROM pii_vault.staff_pii_identities', 'Viewer cannot read PII identities');

SET LOCAL app."current_role" = 'Operator';
SELECT throws_ok(
    format('INSERT INTO matching_core.match_proposals (tenant_id, order_id, staff_id, base_score_bp, final_score_bp)
            VALUES (%L, %L, %L, 8000, 8500)', :'tenant_a', refs.order_id, refs.staff_id),
    '23503', NULL, refs.description
)
FROM (VALUES
    (:'tenant_b', :'tenant_a', 'An own-tenant proposal cannot reference another tenant''s order'),
    (:'tenant_a', :'tenant_b', 'An own-tenant proposal cannot reference another tenant''s staff')
) AS refs(order_id, staff_id, description);
SELECT throws_ok(
    format('UPDATE matching_core.match_proposals SET staff_id = %L WHERE tenant_id = %L', :'tenant_b', :'tenant_a'),
    '23503', NULL, 'A proposal update cannot move its staff reference outside the tenant'
);
SELECT throws_ok(
    format('DELETE FROM matching_core.job_orders WHERE tenant_id = %L AND order_id = %L', :'tenant_a', :'tenant_a'),
    '23503', NULL, 'Removing a referenced order cannot orphan or silently delete a proposal'
);
SELECT throws_ok(
    format('DELETE FROM matching_core.staff_profiles WHERE tenant_id = %L AND staff_id = %L', :'tenant_a', :'tenant_a'),
    '23503', NULL, 'Removing a referenced staff profile cannot orphan or silently delete a proposal'
);

SELECT throws_ok(
    format('INSERT INTO matching_core.%I (tenant_id, %I, source_revision, extracted_json, embedding_vec,
                    schema_valid, confidence_score, gate_status)
            VALUES (%L, %L, %L, %L, ARRAY[1.0], true, 0.95, ''auto_approved'')',
           staging, entity_id, :'tenant_a', :'tenant_a', revision, '{"contains_discriminatory_terms":false}'),
    '23514', NULL, staging || ': a ' || label || ' revision cannot be staged even with approval'
)
FROM (VALUES ('job_order_ai_staging', 'order_id'), ('staff_ai_staging', 'staff_id')) AS sources(staging, entity_id)
CROSS JOIN (VALUES (2, 'future'), (0, 'stale')) AS versions(revision, label);
SELECT throws_ok(
    format('INSERT INTO matching_core.%I (tenant_id, %I, source_revision, extracted_json, embedding_vec)
            VALUES (%L, %L, 1, %L, ARRAY[1.0])', staging, entity_id, :'tenant_a', :'tenant_b', '{}'),
    '23503', NULL, staging || ': a source must exist in the same tenant'
)
FROM (VALUES ('job_order_ai_staging', 'order_id'), ('staff_ai_staging', 'staff_id')) AS sources(staging, entity_id);

UPDATE matching_core.job_orders SET title = 'Revised job' WHERE tenant_id = :'tenant_a';
UPDATE matching_core.staff_profiles SET resume_search_text = 'Revised staff' WHERE tenant_id = :'tenant_a';
SELECT throws_ok(
    format('UPDATE matching_core.%I SET source_revision = 2 WHERE tenant_id = %L', staging, :'tenant_a'),
    '23514', NULL, staging || ': a retained artifact cannot be retagged to the current revision'
)
FROM (VALUES ('job_order_ai_staging'), ('staff_ai_staging')) AS sources(staging);

SELECT is(pg_temp.affected_rows(format('DELETE FROM %s WHERE tenant_id = $1', relation), :'tenant_a'),
          1::bigint, relation || ': tenant A can delete its own row')
FROM rls_tests ORDER BY sequence DESC;

RESET ROLE;
DELETE FROM saas_control.tenants WHERE tenant_id = :'tenant_b';
SELECT is_empty(
    format('SELECT 1 FROM matching_core.match_proposals WHERE tenant_id = %L', :'tenant_b'),
    'Tenant deletion still cascades to its proposals'
);
SELECT is_empty(
    format('SELECT 1 FROM matching_core.%I WHERE tenant_id = %L', staging, :'tenant_b'),
    staging || ': tenant deletion removes its source-derived staging rows'
)
FROM (VALUES ('job_order_ai_staging'), ('staff_ai_staging')) AS sources(staging);

SELECT * FROM finish();
ROLLBACK;
