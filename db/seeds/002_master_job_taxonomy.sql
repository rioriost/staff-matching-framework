-- =============================================================================
-- 002_master_job_taxonomy.sql
-- Staffing Industry Job Taxonomy (ISCO-08 & Japanese Dispatch Act Classifications)
-- =============================================================================

INSERT INTO master_job_categories (job_category_code, isco_08_code, category_name_ja, category_group, legal_dispatch_allowed, restriction_law_article, standard_margin_bp) VALUES
('IT-SWE-RUST', '2512', 'システムエンジニア（Rust/クラウド基盤）', 'IT・エンジニアリング', TRUE, NULL, 3200),
('IT-DATA-AI', '2511', 'データエンジニア・AIアナリスト', 'IT・エンジニアリング', TRUE, NULL, 3400),
('IT-HELPDESK', '3512', '社内ITヘルプデスク・キッティング', 'IT・エンジニアリング', TRUE, NULL, 2800),
('OFFICE-FIN', '3313', '経理・財務・インボイス処理事務', 'オフィスワーク', TRUE, NULL, 2600),
('OFFICE-HR', '4416', '人事・労務・社会保険手続事務', 'オフィスワーク', TRUE, NULL, 2700),
('MFG-FORKLIFT', '8344', 'フォークリフト・高度物流オペレーター', '製造・物流', TRUE, NULL, 2500),
('MFG-CHEM-HAZ', '3133', '危険物取扱（乙種第4類）化学プラント保全', '製造・物流', TRUE, NULL, 3000),
('MED-NURSE-TOUR', '2221', '健診・巡回看護師（特例紹介予定派遣）', '医療・介護', TRUE, '労働者派遣法施行令第2条（紹介予定派遣等特例）', 3100),
('PROHIB-PORT', '9333', '港湾運送業務（派遣禁止業務）', '法令禁止業務', FALSE, '労働者派遣法第4条第1項第1号', 0),
('PROHIB-CONST', '9313', '建設現場直接作業（派遣禁止業務）', '法令禁止業務', FALSE, '労働者派遣法第4条第1項第2号', 0),
('PROHIB-SECURITY', '5414', '警備業法第2条規定業務（派遣禁止業務）', '法令禁止業務', FALSE, '労働者派遣法第4条第1項第3号', 0)
ON CONFLICT (job_category_code) DO NOTHING;
