-- =============================================================================
-- 005_demo_tenants_and_operators.sql
-- Reference Tenants (SharedPoolRls & DeploymentStamp), Staff, Jobs, and Operator Weights
-- =============================================================================

INSERT INTO saas_tenants (tenant_id, tenant_slug, tenant_name, isolation_mode, stamp_id, deployment_stack, stack_status, azure_region, storage_container, key_vault_key_uri) VALUES
('11111111-1111-1111-1111-111111111111', 'tokyo-staffing', '東京スタッフィング株式会社', 'SharedPoolRls', 10, 'stack-rls-tokyo-staffing', 'Succeeded', 'japaneast', 'tenant-11111111-1111-1111-1111-111111111111', 'https://kv-staffmatch.vault.azure.net/keys/cmk-tokyo-staffing'),
('22222222-2222-2222-2222-222222222222', 'kansai-career', '関西キャリアパートナーズ株式会社', 'SharedPoolRls', 10, 'stack-rls-kansai-career', 'Succeeded', 'japaneast', 'tenant-22222222-2222-2222-2222-222222222222', 'https://kv-staffmatch.vault.azure.net/keys/cmk-kansai-career'),
('33333333-3333-3333-3333-333333333333', 'global-med-temp', 'グローバルメディカル派遣株式会社', 'DeploymentStamp', 20, 'stack-stamp-global-med-temp', 'Succeeded', 'japaneast', 'tenant-stamp-global-med-temp', 'https://kv-stamp-med.vault.azure.net/keys/cmk-global-med-temp')
ON CONFLICT (tenant_id) DO NOTHING;

INSERT INTO operator_weight_profiles (tenant_id, operator_id, w_skill_bp, w_commute_bp, w_wage_bp, w_retention_bp, w_culture_bp, evaluation_count) VALUES
('11111111-1111-1111-1111-111111111111', 'op-sato', 3600, 2200, 1800, 1500, 900, 42),
('11111111-1111-1111-1111-111111111111', 'op-suzuki', 3000, 1400, 3200, 1400, 1000, 38),
('22222222-2222-2222-2222-222222222222', 'op-tanaka', 3500, 2000, 2000, 1500, 1000, 19)
ON CONFLICT (tenant_id, operator_id) DO NOTHING;

INSERT INTO tenant_wasm_plugins (plugin_id, tenant_id, plugin_name, version, hook_point, max_fuel, max_memory_mb, cosign_signature_sha256, enabled) VALUES
('plg-hazard-pay-bonus', '11111111-1111-1111-1111-111111111111', '危険物取扱者乙4類・製造安全スコア加算プラグイン', '1.2.0', 'scoring-hook', 500000, 16, 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855', TRUE),
('plg-med-license-gate', '33333333-3333-3333-3333-333333333333', '看護師・臨床検査技師 免許番号有効期限ゲート', '2.0.1', 'compliance-hook', 500000, 16, '8f434346648f6b96df89dda901c5176b10a6d83961dd3c1ac88b59b2dc327aa4', TRUE)
ON CONFLICT (tenant_id, plugin_id) DO NOTHING;
