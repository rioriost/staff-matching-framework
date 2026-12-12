-- =============================================================================
-- 006_horizon_5schemas_seed.sql
-- Seed Data for the 5 Logical Schemas:
--   saas_control, industry_master, pii_vault, matching_core, contract_finance
-- =============================================================================

-- 1. saas_control: Tenants, Placements (with Fencing Tokens), and Intra-Tenant Roles
INSERT INTO saas_control.tenants (tenant_id, tenant_slug, company_legal_name, dispatch_license_no, license_valid_until, plan_tier, status) VALUES
('11111111-1111-1111-1111-111111111111', 'tokyo-staffing', '東京エキスパート派遣株式会社', '派13-308101', '2029-03-31', 'standard', 'active'),
('22222222-2222-2222-2222-222222222222', 'mirai-med', 'みらいメディカルスタッフィング株式会社', '派27-304512', '2028-09-30', 'enterprise_stamp', 'active')
ON CONFLICT (tenant_id) DO NOTHING;

INSERT INTO saas_control.tenant_placements (
    tenant_id, isolation_mode, placement_generation, horizondb_writer_host, horizondb_reader_host,
    horizondb_database_name, blob_account_url, blob_container_prefix, servicebus_namespace,
    keyvault_key_uri, entra_uami_client_id
) VALUES
(
    '11111111-1111-1111-1111-111111111111', 'shared_rls', 1,
    'hdb-udmrce5crt77y.japaneast.horizondb.postgres.database.azure.com',
    'hdb-udmrce5crt77y-ro.japaneast.horizondb.postgres.database.azure.com',
    'postgres',
    'https://studmrce5crt77y.blob.core.windows.net',
    'tenant-11111111-1111-1111-1111-111111111111',
    'sb-staffmatch-shared',
    'https://kv-udmrce5crt77y.vault.azure.net/keys/cmk-tokyo-staffing',
    'aaaa1111-1111-1111-1111-111111111111'
),
(
    '22222222-2222-2222-2222-222222222222', 'deployment_stamp', 2,
    'hdb-stamp-mirai.japaneast.horizondb.postgres.database.azure.com',
    'hdb-stamp-mirai-ro.japaneast.horizondb.postgres.database.azure.com',
    'postgres',
    'https://ststampmirai.blob.core.windows.net',
    'tenant-stamp-mirai-med',
    'sb-stamp-mirai',
    'https://kv-stamp-mirai.vault.azure.net/keys/cmk-mirai-med',
    'bbbb2222-2222-2222-2222-222222222222'
)
ON CONFLICT (tenant_id) DO NOTHING;

-- 2. industry_master: Prefectures, Municipalities, Rail Stations, Travel Matrix, MHLW Occupations, Labor Law Rules
INSERT INTO industry_master.m_jis_prefectures (pref_cd, pref_name, region_block, current_min_hourly_wage, min_wage_effective_date) VALUES
('11', '埼玉県', '関東', 1078, '2026-10-01'),
('12', '千葉県', '関東', 1076, '2026-10-01'),
('13', '東京都', '関東', 1163, '2026-10-01'),
('14', '神奈川県', '関東', 1162, '2026-10-01'),
('27', '大阪府', '近畿', 1114, '2026-10-01')
ON CONFLICT (pref_cd) DO NOTHING;

INSERT INTO industry_master.m_jis_municipalities (municipality_cd, pref_cd, municipality_name, centroid_lat, centroid_lon) VALUES
('13101', '13', '千代田区', 35.6940, 139.7536),
('13103', '13', '港区', 35.6581, 139.7516),
('13104', '13', '新宿区', 35.6938, 139.7034),
('13113', '13', '渋谷区', 35.6618, 139.7041),
('13109', '13', '品川区', 35.6092, 139.7302),
('14103', '14', '横浜市西区', 35.4658, 139.6223),
('27127', '27', '大阪市北区', 34.7055, 135.4983),
('27128', '27', '大阪市中央区', 34.6813, 135.5094)
ON CONFLICT (municipality_cd) DO NOTHING;

INSERT INTO industry_master.m_rail_stations (station_cd, station_name, line_name, operator_name, municipality_cd, station_lat, station_lon) VALUES
('ST-TOKYO', '東京', 'JR山手線・中央線・東海道線', 'JR東日本', '13101', 35.681236, 139.767125),
('ST-SHINJUKU', '新宿', 'JR山手線・中央線・小田急線', 'JR東日本', '13104', 35.689592, 139.700413),
('ST-SHIBUYA', '渋谷', 'JR山手線・東急東横線・銀座線', 'JR東日本', '13113', 35.658034, 139.701636),
('ST-SHINAGAWA', '品川', 'JR山手線・京浜東北線・東海道線', 'JR東日本', '13109', 35.628471, 139.738760),
('ST-YOKOHAMA', '横浜', 'JR東海道線・横須賀線・東急東横線', 'JR東日本', '14103', 35.465786, 139.622313),
('ST-UMEDA', '梅田', 'Osaka Metro御堂筋線・JR大阪環状線', 'Osaka Metro', '27127', 34.702485, 135.495951),
('ST-NAMBA', '難波', 'Osaka Metro御堂筋線・南海本線', 'Osaka Metro', '27128', 34.666107, 135.501409)
ON CONFLICT (station_cd) DO NOTHING;

INSERT INTO industry_master.m_station_travel_matrix (from_station_cd, to_station_cd, travel_minutes, transfer_count, distance_km, estimated_monthly_pass) VALUES
('ST-SHINJUKU', 'ST-TOKYO', 14, 0, 6.8, 6280),
('ST-SHINJUKU', 'ST-SHINAGAWA', 19, 0, 9.7, 6800),
('ST-SHINJUKU', 'ST-YOKOHAMA', 33, 0, 29.4, 14200),
('ST-SHIBUYA', 'ST-TOKYO', 18, 1, 7.2, 6500),
('ST-SHIBUYA', 'ST-SHINAGAWA', 13, 0, 5.4, 5800),
('ST-SHIBUYA', 'ST-YOKOHAMA', 28, 0, 24.2, 11800),
('ST-SHINAGAWA', 'ST-TOKYO', 11, 0, 6.2, 5900),
('ST-SHINAGAWA', 'ST-SHINAGAWA', 3, 0, 1.2, 0),
('ST-SHINAGAWA', 'ST-YOKOHAMA', 17, 0, 20.3, 9800),
('ST-YOKOHAMA', 'ST-TOKYO', 26, 0, 27.6, 13900),
('ST-YOKOHAMA', 'ST-SHINAGAWA', 17, 0, 20.3, 9800),
('ST-YOKOHAMA', 'ST-YOKOHAMA', 4, 0, 1.5, 0),
('ST-UMEDA', 'ST-UMEDA', 4, 0, 1.8, 0),
('ST-NAMBA', 'ST-UMEDA', 9, 0, 4.3, 8100)
ON CONFLICT (from_station_cd, to_station_cd) DO NOTHING;

INSERT INTO industry_master.m_mhlw_occupations (occupation_cd, major_category_name, middle_category_name, minor_category_name, is_dispatch_prohibited, is_day_dispatch_exempt, agreement_std_hourly_yen) VALUES
('ISCO-2512', '専門的・技術的職業', '情報処理・通信技術者', 'ソフトウェア開発技術者・クラウドSRE', FALSE, TRUE, 2450),
('ISCO-4120', '事務的職業', '会計事務従事者', '英文経理・SAP財務会計事務', FALSE, FALSE, 1780),
('ISCO-2221', '専門的・技術的職業', '保健医療専門職', '正看護師（紹介予定派遣対象）', FALSE, FALSE, 2250)
ON CONFLICT (occupation_cd) DO NOTHING;

INSERT INTO industry_master.m_labor_law_rules (rule_code, law_category, rule_title, rule_params_json, effective_from, description) VALUES
('LSA-ART36-GEN', 'labor_standards_act', '労基法第36条 時間外労働の上限規制（原則）', '{"monthly_limit_hours": 45, "annual_limit_hours": 360}'::jsonb, '2024-04-01', '原則月45時間・年360時間を上限とする法定ハード制約'),
('WDA-ART40-2', 'worker_dispatching_act', '労働者派遣法第40条の2・第40条の3 3年抵触日制限', '{"max_tenure_days": 1095, "cooling_months": 3}'::jsonb, '2015-09-30', '同一事業所・同一組織単位における3年（1095日）の上限規制'),
('WDA-ART40-9', 'worker_dispatching_act', '労働者派遣法第40条の9 離職後1年以内の元の雇用主への派遣禁止', '{"prohibited_months_after_separation": 12}'::jsonb, '2012-10-01', '直接雇用から離職後1年以内の派遣先への派遣をハードブロック')
ON CONFLICT (rule_code) DO NOTHING;

-- 3. matching_core & contract_finance & pii_vault seed records for Tenant A
INSERT INTO matching_core.staff_profiles (
    tenant_id, staff_id, branch_id, display_code, masked_name, nearest_station_cd,
    station_walk_minutes, max_commute_minutes, desired_min_wage, availability_status,
    available_from, verified_qual_codes, recent_1yr_direct_employer_ids,
    day_dispatch_exception_eligible, resume_search_text, revision
) VALUES
(
    '11111111-1111-1111-1111-111111111111',
    'aaaaaaaa-0001-0001-0001-000000000001',
    'b0000000-0000-0000-0000-000000000001',
    'STF-1001', '高* 健* (32歳)', 'ST-SHINJUKU',
    6, 60, 2900, 'available', '2026-04-01',
    ARRAY['Azure Solutions Architect Expert', 'Rust実務3年', 'TOEIC 860'],
    '{}', TRUE,
    'Rust TypeScript Azure HorizonDB Container Apps Kubernetes 高並列API開発 5年',
    1
),
(
    '11111111-1111-1111-1111-111111111111',
    'aaaaaaaa-0001-0001-0001-000000000002',
    'b0000000-0000-0000-0000-000000000001',
    'STF-1002', '渡* 彩* (29歳)', 'ST-SHIBUYA',
    7, 60, 2300, 'available', '2026-04-01',
    ARRAY['日商簿記1級', 'TOEIC 905', 'SAP FI認定', '応用情報技術者'],
    '{}', TRUE,
    'SAP S/4HANA FI CO 英文経理 連結決算 国際税務 BPO 4年',
    1
)
ON CONFLICT (tenant_id, staff_id) DO NOTHING;

INSERT INTO matching_core.job_orders (
    tenant_id, order_id, branch_id, client_id, org_unit_id, job_code, title,
    work_station_cd, occupation_cd, min_pay_rate, max_pay_rate, bill_rate,
    start_date, end_date, contract_days, headcount_limit, required_qual_codes,
    search_query_text, status, revision
) VALUES
(
    '11111111-1111-1111-1111-111111111111',
    'cccccccc-0001-0001-0001-000000000001',
    'b0000000-0000-0000-0000-000000000001',
    'd0000000-0000-0000-0000-000000000101',
    'e0000000-0000-0000-0000-000000000101',
    'JOB-2026-01',
    'クラウド基盤SRE・Rust/HorizonDB バックエンド開発派遣',
    'ST-TOKYO', 'ISCO-2512', 2800, 3100, 4200,
    '2026-04-01', '2027-03-31', 365, 2,
    ARRAY['Azure Solutions Architect Expert'],
    'Rust Azure HorizonDB Kubernetes SRE',
    'open', 1
),
(
    '11111111-1111-1111-1111-111111111111',
    'cccccccc-0001-0001-0001-000000000002',
    'b0000000-0000-0000-0000-000000000001',
    'd0000000-0000-0000-0000-000000000102',
    'e0000000-0000-0000-0000-000000000102',
    'JOB-2026-02',
    'グローバル財務会計・SAP S/4HANA 英文経理スペシャリスト',
    'ST-SHINAGAWA', 'ISCO-4120', 2200, 2450, 3350,
    '2026-04-01', '2027-03-31', 365, 1,
    ARRAY['日商簿記1級', 'TOEIC 905'],
    'SAP FI 英文経理 連結決算',
    'open', 1
)
ON CONFLICT (tenant_id, order_id) DO NOTHING;

INSERT INTO matching_core.job_order_ai_staging (
    tenant_id, order_id, source_revision, extracted_json, embedding_vec,
    schema_valid, confidence_score, gate_status
) VALUES
(
    '11111111-1111-1111-1111-111111111111',
    'cccccccc-0001-0001-0001-000000000001',
    1,
    '{"inferred_skills": ["Rust", "Azure HorizonDB", "Kubernetes"], "workplace_env_tags": ["ハイブリッド勤務", "OJT充実"], "ojt_support_level": "high", "contains_discriminatory_terms": false}'::jsonb,
    ARRAY[0.95, 0.90, 0.22, 0.86, 0.14, 0.78, 0.91, 0.85],
    TRUE, 0.96, 'auto_approved'
),
(
    '11111111-1111-1111-1111-111111111111',
    'cccccccc-0001-0001-0001-000000000002',
    1,
    '{"inferred_skills": ["SAP FI", "英文経理", "USCPA知識"], "workplace_env_tags": ["外資系", "英語活用"], "ojt_support_level": "medium", "contains_discriminatory_terms": false}'::jsonb,
    ARRAY[0.34, 0.26, 0.94, 0.89, 0.18, 0.92, 0.42, 0.81],
    TRUE, 0.95, 'auto_approved'
)
ON CONFLICT (tenant_id, order_id, source_revision) DO NOTHING;

INSERT INTO matching_core.staff_ai_staging (
    tenant_id, staff_id, source_revision, extracted_json, embedding_vec,
    schema_valid, confidence_score, gate_status
) VALUES
(
    '11111111-1111-1111-1111-111111111111',
    'aaaaaaaa-0001-0001-0001-000000000001',
    1,
    '{"verified_skills": ["Rust", "Azure Solutions Architect Expert", "PostgreSQL"]}'::jsonb,
    ARRAY[0.94, 0.88, 0.25, 0.82, 0.15, 0.76, 0.91, 0.84],
    TRUE, 0.97, 'auto_approved'
),
(
    '11111111-1111-1111-1111-111111111111',
    'aaaaaaaa-0001-0001-0001-000000000002',
    1,
    '{"verified_skills": ["日商簿記1級", "TOEIC 905", "SAP FI認定"]}'::jsonb,
    ARRAY[0.38, 0.30, 0.92, 0.88, 0.20, 0.91, 0.45, 0.79],
    TRUE, 0.96, 'auto_approved'
)
ON CONFLICT (tenant_id, staff_id, source_revision) DO NOTHING;

INSERT INTO contract_finance.client_workplaces (
    tenant_id, workplace_id, client_company_id, workplace_name, municipality_cd,
    office_conflict_date, credit_limit_yen
) VALUES
(
    '11111111-1111-1111-1111-111111111111',
    'f0000000-0000-0000-0000-000000000101',
    'd0000000-0000-0000-0000-000000000101',
    'メトロポリタンフィナンシャル丸の内本社',
    '13101', '2028-09-30', 50000000
),
(
    '11111111-1111-1111-1111-111111111111',
    'f0000000-0000-0000-0000-000000000102',
    'd0000000-0000-0000-0000-000000000102',
    'パシフィック商事品川インターシティ',
    '13109', '2028-12-31', 35000000
)
ON CONFLICT (tenant_id, workplace_id) DO NOTHING;

INSERT INTO pii_vault.staff_pii_identities (
    tenant_id, staff_id, branch_id,
    legal_name_cipher, kana_name_cipher, birth_date_cipher,
    full_address_cipher, phone_cipher, email_cipher, dek_key_version
) VALUES
(
    '11111111-1111-1111-1111-111111111111',
    'aaaaaaaa-0001-0001-0001-000000000001',
    'b0000000-0000-0000-0000-000000000001',
    convert_to('高橋 健太', 'UTF8'),
    convert_to('タカハシ ケンタ', 'UTF8'),
    convert_to('1994-05-14', 'UTF8'),
    convert_to('東京都新宿区西新宿3-7-21-1204', 'UTF8'),
    convert_to('090-3841-9901', 'UTF8'),
    convert_to('k.takahashi.stf1001@example.jp', 'UTF8'),
    1
),
(
    '11111111-1111-1111-1111-111111111111',
    'aaaaaaaa-0001-0001-0001-000000000002',
    'b0000000-0000-0000-0000-000000000001',
    convert_to('渡辺 彩花', 'UTF8'),
    convert_to('ワタナベ アヤカ', 'UTF8'),
    convert_to('1997-08-22', 'UTF8'),
    convert_to('東京都渋谷区桜丘町18-4-603', 'UTF8'),
    convert_to('080-5192-4410', 'UTF8'),
    convert_to('a.watanabe.stf1002@example.jp', 'UTF8'),
    1
)
ON CONFLICT (tenant_id, staff_id) DO NOTHING;

INSERT INTO matching_core.match_proposals (
    tenant_id, proposal_id, order_id, staff_id, base_score_bp, final_score_bp, status
) VALUES
(
    '11111111-1111-1111-1111-111111111111',
    '40000000-0000-0000-0000-000000004001',
    'cccccccc-0001-0001-0001-000000000001',
    'aaaaaaaa-0001-0001-0001-000000000001',
    9200,
    9450,
    'proposed'
)
ON CONFLICT (tenant_id, proposal_id) DO NOTHING;

