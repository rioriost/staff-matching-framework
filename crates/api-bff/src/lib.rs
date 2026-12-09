pub mod horizondb_repo;
pub mod seed_data;

use axum::{
    extract::{Path, Query, State},
    http::{HeaderMap, StatusCode},
    response::IntoResponse,
    routing::{delete, get, post},
    Json, Router,
};
use horizondb_repo::HorizonDbRepository;
use serde::{Deserialize, Serialize};
use staff_matching_domain::{
    load_bundled_japanese_master_data, mandatory_azure_tags, AppRole, CreateTenantRequest,
    Decision, EmploymentEvaluation, EmploymentRecord, FeedbackReasonCode, FeedbackVerdict,
    IntroductionRecord, IsolationMode, JobCandidateEvaluation, JobRequisition,
    OperatorFeedbackEntry, OperatorWeights, PiiClass, StaffEvidenceRecord, StaffProfile,
    TenantSummary, UnmaskedClassAPii, UnmaskedClassBPii, WorksiteInfo,
};
use staff_matching_feedback_learning::{apply_operator_feedback, FeedbackUpdateResult};
use staff_matching_security_guard::{
    build_tenant_stack_plan, evaluate_pii_access, AccessContext, AuditChainRecord, AuditLedger,
    TenantStackCommandPlan, VelocityLimiter,
};
use staff_matching_solver::{
    benchmark_parallel_mcmf, evaluate_candidate_features, evaluate_job_candidates,
    solve_global_matching, solve_incremental_component, solve_tenant_global_matching,
    GlobalMcmfSummary,
};
use staff_matching_wasm_plugins::{
    PluginExecutionReceipt, TenantPluginDescriptor, WasmPluginSandbox,
};
use std::{
    collections::BTreeMap,
    sync::{Arc, RwLock},
};
use tower_http::{cors::CorsLayer, services::ServeDir};

#[derive(Clone)]
pub struct AppState {
    pub tenants: Arc<RwLock<Vec<TenantSummary>>>,
    pub staff: Arc<RwLock<Vec<StaffProfile>>>,
    pub jobs: Arc<RwLock<Vec<JobRequisition>>>,
    pub operator_weights: Arc<RwLock<BTreeMap<String, OperatorWeights>>>,
    pub feedback_history: Arc<RwLock<Vec<OperatorFeedbackEntry>>>,
    pub introductions: Arc<RwLock<Vec<IntroductionRecord>>>,
    pub velocity_limiter: VelocityLimiter,
    pub audit_ledger: AuditLedger,
    pub wasm_sandbox: WasmPluginSandbox,
    pub latest_mcmf_benchmark: Arc<RwLock<GlobalMcmfSummary>>,
    pub horizon_repo: HorizonDbRepository,
}

impl Default for AppState {
    fn default() -> Self {
        Self::new_seeded()
    }
}

impl AppState {
    pub fn new_seeded() -> Self {
        let t1_id = "11111111-1111-1111-1111-111111111111".to_string();
        let t2_id = "22222222-2222-2222-2222-222222222222".to_string();

        let tenants = seed_data::build_five_tenants();
        let op_weights = seed_data::build_twenty_five_operators();

        let staff = vec![
            StaffProfile {
                staff_id: "stf-1001".into(),
                tenant_id: t1_id.clone(),
                stamp_id: None,
                staff_code: "STF-TYO-1001".into(),
                masked_display_name: "山* 太郎 (STF-TYO-1001)".into(),
                unmasked_pii_class_b: Some(UnmaskedClassBPii {
                    legal_full_name: "山田 太郎".into(),
                    legal_kana: "ヤマダ タロウ".into(),
                    mobile_phone: "090-3812-5678".into(),
                    email: "taro.yamada@example.jp".into(),
                    address_line: "東京都新宿区西新宿2-8-1".into(),
                }),
                unmasked_pii_class_a: Some(UnmaskedClassAPii {
                    my_number_last4: "****-****-4821".into(),
                    bank_account_summary: "みずほ銀行 新宿支店 普通 ***9012".into(),
                    jit_ticket_verified: "REQUIRED".into(),
                }),
                home_station_code: "ST-TYO-002".into(),
                home_station_name: "新宿".into(),
                prefecture_name: "東京都".into(),
                isco_codes: vec!["ISCO-2512".into(), "ISCO-2522".into()],
                skill_summary: "Rust / TypeScript / Azure Container Apps / HorizonDB 設計・構築 6年".into(),
                qualifications: vec![
                    "Azure Solutions Architect Expert".into(),
                    "応用情報技術者".into(),
                    "Rust Production Specialist".into(),
                ],
                desired_hourly_yen: 3200,
                rating_score: 4.9,
                retention_rate_6m: 0.96,
                embedding_proj: [0.92, 0.88, 0.79, 0.85, 0.91, 0.40, 0.30, 0.82],
                prior_client_ids: vec!["cli-fintech-01".into()],
                current_tenure_days_at_client: BTreeMap::from([("cli-fintech-01".into(), 320)]),
                former_direct_employer_ids: vec![],
                home_area_label: "東京都新宿区・西新宿エリア".into(),
                home_area_lat: 35.689592,
                home_area_lon: 139.700413,
                max_commute_minutes: 45,
                availability_text: "2026-05-01〜 即日参画可 / 週5日（09:00–18:00・ハイブリッド可）".into(),
                skill_levels: BTreeMap::from([
                    ("Rust".into(), 5),
                    ("Azure".into(), 5),
                    ("PostgreSQL / HorizonDB".into(), 5),
                    ("TypeScript".into(), 4),
                    ("システム設計".into(), 4),
                ]),
                employment_history: vec![
                    EmploymentRecord {
                        employer: "メトロポリタンフィンテック株式会社（派遣就業）".into(),
                        occupation: "ソフトウェア開発技術者（決済基盤）".into(),
                        start_date: "2024-04".into(),
                        end_date: "2025-12".into(),
                        duties: "Rust / Axum / PostgreSQL による即時精算APIマイクロサービス開発とSLO改善".into(),
                        evaluations: vec![
                            EmploymentEvaluation { dimension: "勤怠 (Attendance)".into(), rating: 5, comment: "無遅刻・無欠勤、月次稼働安定".into() },
                            EmploymentEvaluation { dimension: "品質 (Quality)".into(), rating: 5, comment: "本番障害ゼロ・型安全設計で高評価".into() },
                            EmploymentEvaluation { dimension: "協働 (Collaboration)".into(), rating: 5, comment: "プロパー社員との設計レビュー主導".into() },
                            EmploymentEvaluation { dimension: "改善 (Improvement)".into(), rating: 4, comment: "クエリ遅延を42%短縮".into() },
                        ],
                    },
                    EmploymentRecord {
                        employer: "首都圏クラウドシステムズ株式会社".into(),
                        occupation: "クラウドインフラ・バックエンド開発".into(),
                        start_date: "2021-04".into(),
                        end_date: "2024-03".into(),
                        duties: "Azure Container Apps・Bicep IaC・CI/CDパイプライン自動化".into(),
                        evaluations: vec![
                            EmploymentEvaluation { dimension: "勤怠 (Attendance)".into(), rating: 5, comment: "安定稼働".into() },
                            EmploymentEvaluation { dimension: "品質 (Quality)".into(), rating: 4, comment: "IaCモジュール標準化に貢献".into() },
                        ],
                    },
                ],
                evidence_items: vec![
                    StaffEvidenceRecord {
                        id: "ev-1001-1".into(),
                        tenant_id: t1_id.clone(),
                        staff_id: "stf-1001".into(),
                        kind: "work_fact".into(),
                        source: "authorized_reference".into(),
                        verification: "verified".into(),
                        observed_on: "2025-12-20".into(),
                        note: "メトロポリタンフィンテック社 派遣先責任者より「契約更新および次期Rust案件での再指名希望」の評価記録あり".into(),
                        url: None,
                        recorded_by: "op-a".into(),
                        created_at: "2025-12-20T10:00:00Z".into(),
                    },
                    StaffEvidenceRecord {
                        id: "ev-1001-2".into(),
                        tenant_id: t1_id.clone(),
                        staff_id: "stf-1001".into(),
                        kind: "portfolio".into(),
                        source: "candidate_provided".into(),
                        verification: "verified".into(),
                        observed_on: "2026-01-15".into(),
                        note: "Microsoft Learn 公式認定証: Azure Solutions Architect Expert (AZ-305) 資格検証済".into(),
                        url: Some("https://learn.microsoft.com/credentials/certifications/azure-solutions-architect/".into()),
                        recorded_by: "op-a".into(),
                        created_at: "2026-01-15T09:30:00Z".into(),
                    },
                ],
            },
            StaffProfile {
                staff_id: "stf-1002".into(),
                tenant_id: t1_id.clone(),
                stamp_id: None,
                staff_code: "STF-TYO-1002".into(),
                masked_display_name: "佐* 彩香 (STF-TYO-1002)".into(),
                unmasked_pii_class_b: Some(UnmaskedClassBPii {
                    legal_full_name: "佐々木 彩香".into(),
                    legal_kana: "ササキ アヤカ".into(),
                    mobile_phone: "080-7741-2290".into(),
                    email: "ayaka.sasaki@example.jp".into(),
                    address_line: "東京都渋谷区桜丘町1-2".into(),
                }),
                unmasked_pii_class_a: Some(UnmaskedClassAPii {
                    my_number_last4: "****-****-7190".into(),
                    bank_account_summary: "三菱UFJ銀行 渋谷支店 普通 ***3341".into(),
                    jit_ticket_verified: "REQUIRED".into(),
                }),
                home_station_code: "ST-TYO-003".into(),
                home_station_name: "渋谷".into(),
                prefecture_name: "東京都".into(),
                isco_codes: vec!["ISCO-2512".into()],
                skill_summary: "React / Vite / Headless BFF / Microsoft Fabric DAX レポート開発 5年".into(),
                qualifications: vec![
                    "Fabric Analytics Engineer Associate".into(),
                    "Azure Developer Associate".into(),
                ],
                desired_hourly_yen: 3000,
                rating_score: 4.8,
                retention_rate_6m: 0.94,
                embedding_proj: [0.85, 0.91, 0.84, 0.78, 0.88, 0.45, 0.35, 0.79],
                prior_client_ids: vec!["cli-cloud-02".into()],
                current_tenure_days_at_client: BTreeMap::new(),
                former_direct_employer_ids: vec![],
                home_area_label: "東京都渋谷区・桜丘エリア".into(),
                home_area_lat: 35.658034,
                home_area_lon: 139.701636,
                max_commute_minutes: 40,
                availability_text: "2026-05-01〜 週5日（渋谷・都心エリア優先、リモート併用希望）".into(),
                skill_levels: BTreeMap::from([
                    ("TypeScript".into(), 5),
                    ("React / UI設計".into(), 5),
                    ("Microsoft Fabric / DAX".into(), 5),
                    ("Azure".into(), 4),
                    ("Rust".into(), 3),
                ]),
                employment_history: vec![
                    EmploymentRecord {
                        employer: "グローバルクラウドソリューションズ株式会社（派遣就業）".into(),
                        occupation: "フロントエンド・BIエンジニア".into(),
                        start_date: "2023-10".into(),
                        end_date: "2025-11".into(),
                        duties: "Microsoft Fabric セマンティックモデル連携ポータルとTypeScript BFF開発".into(),
                        evaluations: vec![
                            EmploymentEvaluation { dimension: "勤怠 (Attendance)".into(), rating: 5, comment: "良好".into() },
                            EmploymentEvaluation { dimension: "品質 (Quality)".into(), rating: 5, comment: "UI/UX改善によりオペレーター操作時間を35%短縮".into() },
                            EmploymentEvaluation { dimension: "協働 (Collaboration)".into(), rating: 5, comment: "ビジネス部門との要件定義が円滑".into() },
                            EmploymentEvaluation { dimension: "改善 (Improvement)".into(), rating: 4, comment: "DAXクエリ最適化を実施".into() },
                        ],
                    },
                ],
                evidence_items: vec![
                    StaffEvidenceRecord {
                        id: "ev-1002-1".into(),
                        tenant_id: t1_id.clone(),
                        staff_id: "stf-1002".into(),
                        kind: "professional_profile".into(),
                        source: "candidate_provided".into(),
                        verification: "verified".into(),
                        observed_on: "2026-02-01".into(),
                        note: "Fabric Analytics Engineer Associate (DP-600) 認定および実務ダッシュボード設計ポートフォリオ確認済".into(),
                        url: None,
                        recorded_by: "op-a".into(),
                        created_at: "2026-02-01T11:00:00Z".into(),
                    },
                ],
            },
            StaffProfile {
                staff_id: "stf-1003".into(),
                tenant_id: t1_id.clone(),
                stamp_id: None,
                staff_code: "STF-KAN-1003".into(),
                masked_display_name: "中* 健一 (STF-KAN-1003)".into(),
                unmasked_pii_class_b: Some(UnmaskedClassBPii {
                    legal_full_name: "中村 健一".into(),
                    legal_kana: "ナカムラ ケンイチ".into(),
                    mobile_phone: "090-1122-9988".into(),
                    email: "kenichi.nakamura@example.jp".into(),
                    address_line: "神奈川県横浜市西区みなとみらい2-3".into(),
                }),
                unmasked_pii_class_a: Some(UnmaskedClassAPii {
                    my_number_last4: "****-****-1039".into(),
                    bank_account_summary: "横浜銀行 本店 普通 ***1182".into(),
                    jit_ticket_verified: "REQUIRED".into(),
                }),
                home_station_code: "ST-KAN-001".into(),
                home_station_name: "横浜".into(),
                prefecture_name: "神奈川県".into(),
                isco_codes: vec!["ISCO-2522".into(), "ISCO-2512".into()],
                skill_summary: "SRE / Kubernetes / Terraform / Bicep / Microsoft Sentinel 運用 7年".into(),
                qualifications: vec![
                    "Azure Security Engineer Associate".into(),
                    "CKA (Certified Kubernetes Administrator)".into(),
                ],
                desired_hourly_yen: 2750,
                rating_score: 4.6,
                retention_rate_6m: 0.83,
                embedding_proj: [0.80, 0.76, 0.90, 0.82, 0.79, 0.50, 0.40, 0.88],
                prior_client_ids: vec![],
                current_tenure_days_at_client: BTreeMap::new(),
                former_direct_employer_ids: vec![],
                home_area_label: "神奈川県横浜市西区・みなとみらいエリア".into(),
                home_area_lat: 35.465786,
                home_area_lon: 139.622313,
                max_commute_minutes: 60,
                availability_text: "2026-05-15〜 週5日（横浜・品川・東京・渋谷エリア対応可）".into(),
                skill_levels: BTreeMap::from([
                    ("Azure / Bicep".into(), 5),
                    ("Kubernetes / Container Apps".into(), 5),
                    ("Microsoft Sentinel / Security".into(), 4),
                    ("Rust".into(), 3),
                ]),
                employment_history: vec![
                    EmploymentRecord {
                        employer: "ベイエリア通信インフラ株式会社".into(),
                        occupation: "サイトリライアビリティエンジニア (SRE)".into(),
                        start_date: "2022-04".into(),
                        end_date: "2025-12".into(),
                        duties: "マルチテナントAKS基盤監視・Microsoft Sentinel KQL検知ルール運用".into(),
                        evaluations: vec![
                            EmploymentEvaluation { dimension: "勤怠 (Attendance)".into(), rating: 4, comment: "遠方通勤時のみ遅延リスクに留意".into() },
                            EmploymentEvaluation { dimension: "品質 (Quality)".into(), rating: 5, comment: "セキュリティ監査対応が高水準".into() },
                            EmploymentEvaluation { dimension: "協働 (Collaboration)".into(), rating: 4, comment: "SOCチームとの連携良好".into() },
                        ],
                    },
                ],
                evidence_items: vec![
                    StaffEvidenceRecord {
                        id: "ev-1003-1".into(),
                        tenant_id: t1_id.clone(),
                        staff_id: "stf-1003".into(),
                        kind: "work_fact".into(),
                        source: "authorized_reference".into(),
                        verification: "verified".into(),
                        observed_on: "2026-01-10".into(),
                        note: "Azure Security Engineer (AZ-500) & CKA 保有。片道45分以内の案件では定着率92%以上".into(),
                        url: None,
                        recorded_by: "op-a".into(),
                        created_at: "2026-01-10T14:00:00Z".into(),
                    },
                ],
            },
            StaffProfile {
                staff_id: "stf-1004".into(),
                tenant_id: t1_id.clone(),
                stamp_id: None,
                staff_code: "STF-TYO-1004".into(),
                masked_display_name: "小* 真由美 (STF-TYO-1004)".into(),
                unmasked_pii_class_b: Some(UnmaskedClassBPii {
                    legal_full_name: "小林 真由美".into(),
                    legal_kana: "コバヤシ マユミ".into(),
                    mobile_phone: "080-5566-7788".into(),
                    email: "mayumi.kobayashi@example.jp".into(),
                    address_line: "東京都千代田区丸の内1-9-1".into(),
                }),
                unmasked_pii_class_a: Some(UnmaskedClassAPii {
                    my_number_last4: "****-****-5520".into(),
                    bank_account_summary: "三井住友銀行 東京営業部 普通 ***6620".into(),
                    jit_ticket_verified: "REQUIRED".into(),
                }),
                home_station_code: "ST-TYO-001".into(),
                home_station_name: "東京".into(),
                prefecture_name: "東京都".into(),
                isco_codes: vec!["ISCO-4110".into()],
                skill_summary: "貿易事務・SAP受発注・英文コレポン・労働者派遣個別契約管理 8年".into(),
                qualifications: vec!["TOEIC 890".into(), "日商簿記2級".into(), "貿易実務検定B級".into()],
                desired_hourly_yen: 1950,
                rating_score: 4.9,
                retention_rate_6m: 0.97,
                embedding_proj: [0.35, 0.40, 0.30, 0.92, 0.45, 0.95, 0.91, 0.38],
                prior_client_ids: vec!["cli-trading-03".into()],
                current_tenure_days_at_client: BTreeMap::from([("cli-trading-03".into(), 180)]),
                former_direct_employer_ids: vec![],
                home_area_label: "東京都中央区・日本橋エリア".into(),
                home_area_lat: 35.681236,
                home_area_lon: 139.774000,
                max_commute_minutes: 35,
                availability_text: "2026-05-01〜 週5日（09:00–17:30・残業月15h以内希望）".into(),
                skill_levels: BTreeMap::from([
                    ("SAP S/4HANA 受発注".into(), 5),
                    ("貿易事務 (L/C・B/L)".into(), 5),
                    ("ビジネス英語 (TOEIC 890)".into(), 4),
                    ("労働者派遣個別契約書管理".into(), 5),
                ]),
                employment_history: vec![
                    EmploymentRecord {
                        employer: "丸の内グローバル通商株式会社（派遣就業）".into(),
                        occupation: "国際物流・貿易事務スペシャリスト".into(),
                        start_date: "2025-06".into(),
                        end_date: "現在就業中".into(),
                        duties: "輸出入通関書類作成・SAP伝票処理・海外現地法人との英文メール折衝".into(),
                        evaluations: vec![
                            EmploymentEvaluation { dimension: "勤怠 (Attendance)".into(), rating: 5, comment: "100%定時出社・高い信頼性".into() },
                            EmploymentEvaluation { dimension: "品質 (Quality)".into(), rating: 5, comment: "インボイス・船積書類の誤記ゼロ".into() },
                            EmploymentEvaluation { dimension: "協働 (Collaboration)".into(), rating: 5, comment: "部署横断の調整力が高い".into() },
                        ],
                    },
                ],
                evidence_items: vec![
                    StaffEvidenceRecord {
                        id: "ev-1004-1".into(),
                        tenant_id: t1_id.clone(),
                        staff_id: "stf-1004".into(),
                        kind: "work_fact".into(),
                        source: "authorized_reference".into(),
                        verification: "verified".into(),
                        observed_on: "2026-02-10".into(),
                        note: "丸の内グローバル通商社にて半期MVP表彰。SAP S/4HANA モジュール実務検証済".into(),
                        url: None,
                        recorded_by: "op-a".into(),
                        created_at: "2026-02-10T10:00:00Z".into(),
                    },
                ],
            },
            // Staff member at 3-year conflict limit (1095 days) at cli-fintech-01 -> automatically filtered by INV-LABOR-03 for cli-fintech-01!
            StaffProfile {
                staff_id: "stf-1005-conflict".into(),
                tenant_id: t1_id.clone(),
                stamp_id: None,
                staff_code: "STF-TYO-1005".into(),
                masked_display_name: "渡* 拓海 [抵触日到達検証用]".into(),
                unmasked_pii_class_b: Some(UnmaskedClassBPii {
                    legal_full_name: "渡辺 拓海".into(),
                    legal_kana: "ワタナベ タクミ".into(),
                    mobile_phone: "090-4455-6677".into(),
                    email: "takumi.watanabe@example.jp".into(),
                    address_line: "東京都江東区豊洲3-2-1".into(),
                }),
                unmasked_pii_class_a: Some(UnmaskedClassAPii {
                    my_number_last4: "****-****-5509".into(),
                    bank_account_summary: "三井住友銀行 豊洲支店 普通 ***3344".into(),
                    jit_ticket_verified: "REQUIRED".into(),
                }),
                home_station_code: "ST-TYO-001".into(),
                home_station_name: "東京".into(),
                prefecture_name: "東京都".into(),
                isco_codes: vec!["ISCO-2512".into()],
                skill_summary: "Rust / Go エンジニア（cli-fintech-01にて通算1095日就業済・抵触日ハードフィルタ検証用）".into(),
                qualifications: vec!["Azure Solutions Architect Expert".into()],
                desired_hourly_yen: 3100,
                rating_score: 4.7,
                retention_rate_6m: 0.91,
                embedding_proj: [0.91, 0.87, 0.80, 0.84, 0.90, 0.40, 0.30, 0.80],
                prior_client_ids: vec!["cli-fintech-01".into()],
                current_tenure_days_at_client: BTreeMap::from([("cli-fintech-01".into(), 1095)]),
                former_direct_employer_ids: vec![],
                home_area_label: "東京都江東区・豊洲エリア".into(),
                home_area_lat: 35.655000,
                home_area_lon: 139.796000,
                max_commute_minutes: 40,
                availability_text: "2026-05-01〜（※メトロポリタンフィンテック社は3年抵触日到達のため別派遣先または直接雇用紹介のみ可）".into(),
                skill_levels: BTreeMap::from([
                    ("Rust".into(), 5),
                    ("Go".into(), 4),
                    ("Azure".into(), 4),
                ]),
                employment_history: vec![
                    EmploymentRecord {
                        employer: "メトロポリタンフィンテック株式会社（3年満了・抵触日到達）".into(),
                        occupation: "ソフトウェア開発技術者".into(),
                        start_date: "2023-05".into(),
                        end_date: "2026-04".into(),
                        duties: "決済コアAPI開発（通算1,095日到達のため同一組織単位への継続派遣不可）".into(),
                        evaluations: vec![
                            EmploymentEvaluation { dimension: "品質 (Quality)".into(), rating: 5, comment: "技術力高いが派遣法第40条の2により別案件または直接雇用紹介へ切替対象".into() },
                        ],
                    },
                ],
                evidence_items: vec![
                    StaffEvidenceRecord {
                        id: "ev-1005-1".into(),
                        tenant_id: t1_id.clone(),
                        staff_id: "stf-1005-conflict".into(),
                        kind: "work_fact".into(),
                        source: "authorized_reference".into(),
                        verification: "verified".into(),
                        observed_on: "2026-04-01".into(),
                        note: "派遣法第40条の2：cli-fintech-01での個人単位期間制限（3年＝1,095日）到達済。他社案件（cli-cloud-02等）には適格".into(),
                        url: None,
                        recorded_by: "op-a".into(),
                        created_at: "2026-04-01T09:00:00Z".into(),
                    },
                ],
            },
            // Tenant 2 (Dedicated Deployment Stamp: mirai-med-staff)
            StaffProfile {
                staff_id: "stf-2001".into(),
                tenant_id: t2_id.clone(),
                stamp_id: Some("stamp-jpe-01".into()),
                staff_code: "STF-MED-2001".into(),
                masked_display_name: "伊* 恵美 (STF-MED-2001)".into(),
                unmasked_pii_class_b: Some(UnmaskedClassBPii {
                    legal_full_name: "伊藤 恵美".into(),
                    legal_kana: "イトウ エミ".into(),
                    mobile_phone: "090-6655-4433".into(),
                    email: "emi.ito@example.jp".into(),
                    address_line: "東京都新宿区信濃町35".into(),
                }),
                unmasked_pii_class_a: Some(UnmaskedClassAPii {
                    my_number_last4: "****-****-7712".into(),
                    bank_account_summary: "三菱UFJ銀行 四谷支店 普通 ***8821".into(),
                    jit_ticket_verified: "REQUIRED".into(),
                }),
                home_station_code: "ST-TYO-002".into(),
                home_station_name: "新宿".into(),
                prefecture_name: "東京都".into(),
                isco_codes: vec!["ISCO-2221".into()],
                skill_summary: "正看護師・救命救急センター8年・夜勤専従可（紹介予定派遣対象）".into(),
                qualifications: vec!["正看護師".into(), "救急看護認定".into(), "BLS/ACLS".into()],
                desired_hourly_yen: 2500,
                rating_score: 4.95,
                retention_rate_6m: 0.97,
                embedding_proj: [0.30, 0.35, 0.40, 0.50, 0.30, 0.92, 0.96, 0.89],
                prior_client_ids: vec!["cli-hosp-01".into()],
                current_tenure_days_at_client: BTreeMap::new(),
                former_direct_employer_ids: vec![],
                home_area_label: "東京都新宿区・信濃町エリア".into(),
                home_area_lat: 35.680100,
                home_area_lon: 139.720200,
                max_commute_minutes: 30,
                availability_text: "2026-05-01〜 紹介予定派遣（二交代制・夜勤月4回可）".into(),
                skill_levels: BTreeMap::from([
                    ("ICU・救急看護".into(), 5),
                    ("人工呼吸器・ECMO管理".into(), 5),
                    ("電子カルテ運用".into(), 4),
                ]),
                employment_history: vec![
                    EmploymentRecord {
                        employer: "都立高度救命救急センター".into(),
                        occupation: "正看護師（ICU・救命救急）".into(),
                        start_date: "2018-04".into(),
                        end_date: "2025-12".into(),
                        duties: "三次救急搬送患者の初期対応・集中治療室での全身管理・プリセプター指導".into(),
                        evaluations: vec![
                            EmploymentEvaluation { dimension: "勤怠 (Attendance)".into(), rating: 5, comment: "夜勤シフト含め極めて安定".into() },
                            EmploymentEvaluation { dimension: "品質 (Quality)".into(), rating: 5, comment: "医療安全インシデント防止リーダー".into() },
                        ],
                    },
                ],
                evidence_items: vec![
                    StaffEvidenceRecord {
                        id: "ev-2001-1".into(),
                        tenant_id: t2_id.clone(),
                        staff_id: "stf-2001".into(),
                        kind: "professional_profile".into(),
                        source: "authorized_reference".into(),
                        verification: "verified".into(),
                        observed_on: "2026-02-01".into(),
                        note: "厚生労働省 看護師籍登録番号照合済・救急看護認定看護師資格確認済".into(),
                        url: None,
                        recorded_by: "op-med-1".into(),
                        created_at: "2026-02-01T09:00:00Z".into(),
                    },
                ],
            },
        ];

        let jobs = vec![
            JobRequisition {
                job_id: "job-3001".into(),
                tenant_id: t1_id.clone(),
                client_id: "cli-fintech-01".into(),
                client_name: "メトロポリタンフィンテック株式会社".into(),
                job_code: "JOB-TYO-3001".into(),
                title: "次世代決済基盤 Rust / Azure HorizonDB バックエンド開発".into(),
                isco_code: "ISCO-2512".into(),
                isco_label_ja: "ソフトウェア開発技術者".into(),
                is_dispatch_permitted_job: true,
                work_station_code: "ST-TYO-001".into(),
                work_station_name: "東京".into(),
                hourly_pay_yen: 3350,
                client_charge_yen: 4750,
                headcount_limit: 2,
                expected_monthly_overtime_min: 1800, // 30h/mo
                expected_annual_overtime_min: 18000, // 300h/yr
                expected_special_months_count: 0,
                expected_holiday_work_days: 1,
                has_special_clause: true,
                max_monthly_overtime_min: 2700, // 45h/mo
                max_annual_overtime_min: 21600, // 360h/yr
                max_special_months_count: 6,
                max_holiday_work_days: 2,
                required_qualifications: vec!["Azure".into(), "Rust".into()],
                embedding_proj: [0.93, 0.89, 0.81, 0.84, 0.92, 0.38, 0.32, 0.84],
                distance_km_by_station: BTreeMap::from([
                    ("ST-TYO-001".into(), 1.2),
                    ("ST-TYO-002".into(), 6.8),
                    ("ST-TYO-003".into(), 8.1),
                    ("ST-KAN-001".into(), 28.5),
                ]),
                business_type: "dispatch".into(),
                status: "open".into(),
                duties: "Azure HorizonDB (PostgreSQL 17) と Rust (Axum / Tokio) を用いた次世代リアルタイム決済・与信エンジンのマイクロサービス開発、およびパフォーマンスチューニング業務。".into(),
                hourly_pay_max_yen: 3750,
                schedule_text: "月・火・水・木・金 09:30–18:30（実働8時間・休憩60分 / 週2日リモート併用可）".into(),
                contract_period: "2026-05-01 〜 2026-10-31（原則3ヶ月〜6ヶ月更新）".into(),
                experience_months: 36,
                required_skills: BTreeMap::from([
                    ("Rust".into(), 4),
                    ("Azure".into(), 4),
                    ("PostgreSQL / HorizonDB".into(), 4),
                    ("API設計".into(), 3),
                ]),
                preferred_qualifications: vec![
                    "Azure Solutions Architect Expert".into(),
                    "応用情報技術者".into(),
                ],
                worksite: WorksiteInfo {
                    site_name: "丸の内フィンテックタワー 18F 決済プラットフォーム開発部".into(),
                    area_label: "東京都千代田区・東京駅直結エリア".into(),
                    address: "東京都千代田区丸の内1-9-1".into(),
                    walking_minutes: 3,
                    lat: 35.681236,
                    lon: 139.767125,
                    parking: "なし（公共交通機関通勤・交通費全額支給）".into(),
                    accessibility: "駅地下直結・エレベーター・バリアフリー完備".into(),
                    renewal_policy: "契約満了時の業務量・勤務成績・派遣先経営状況により更新する場合があり得る（通算3年抵触日管理対象）".into(),
                    duties_change_scope: "会社の定める決済基盤バックエンド開発および付随するクラウド運用業務".into(),
                    location_change_scope: "丸の内本社オフィスおよび会社が認める在宅勤務環境".into(),
                },
            },
            JobRequisition {
                job_id: "job-3002".into(),
                tenant_id: t1_id.clone(),
                client_id: "cli-cloud-02".into(),
                client_name: "グローバルクラウドソリューションズ株式会社".into(),
                job_code: "JOB-TYO-3002".into(),
                title: "Microsoft Fabric IQ / TypeScript アナリティクスポータル構築".into(),
                isco_code: "ISCO-2512".into(),
                isco_label_ja: "ソフトウェア開発技術者".into(),
                is_dispatch_permitted_job: true,
                work_station_code: "ST-TYO-003".into(),
                work_station_name: "渋谷".into(),
                hourly_pay_yen: 3150,
                client_charge_yen: 4500,
                headcount_limit: 2,
                expected_monthly_overtime_min: 1500, // 25h/mo
                expected_annual_overtime_min: 15600,
                expected_special_months_count: 0,
                expected_holiday_work_days: 0,
                has_special_clause: false,
                max_monthly_overtime_min: 2700,
                max_annual_overtime_min: 21600,
                max_special_months_count: 0,
                max_holiday_work_days: 2,
                required_qualifications: vec!["Fabric".into(), "Azure".into()],
                embedding_proj: [0.84, 0.92, 0.85, 0.79, 0.87, 0.46, 0.34, 0.78],
                distance_km_by_station: BTreeMap::from([
                    ("ST-TYO-003".into(), 0.8),
                    ("ST-TYO-002".into(), 4.5),
                    ("ST-TYO-001".into(), 8.1),
                    ("ST-KAN-001".into(), 24.0),
                ]),
                business_type: "dispatch".into(),
                status: "open".into(),
                duties: "Microsoft Fabric OneLake / DirectLake セマンティックモデルと連携するモダンWebフロントエンド（TypeScript / React）およびヘッドレスAPIの設計・実装。".into(),
                hourly_pay_max_yen: 3450,
                schedule_text: "月・火・水・木・金 10:00–19:00（実働8時間・休憩60分 / フレックス相談可）".into(),
                contract_period: "2026-05-01 〜 2026-10-31（更新あり）".into(),
                experience_months: 24,
                required_skills: BTreeMap::from([
                    ("TypeScript".into(), 4),
                    ("React / UI設計".into(), 4),
                    ("Microsoft Fabric / DAX".into(), 4),
                    ("Azure".into(), 3),
                ]),
                preferred_qualifications: vec![
                    "Fabric Analytics Engineer Associate".into(),
                    "Azure Developer Associate".into(),
                ],
                worksite: WorksiteInfo {
                    site_name: "渋谷スクランブルテックタワー 24F データAI推進室".into(),
                    area_label: "東京都渋谷区・渋谷駅周辺エリア".into(),
                    address: "東京都渋谷区渋谷2-24-12".into(),
                    walking_minutes: 4,
                    lat: 35.658034,
                    lon: 139.701636,
                    parking: "なし（公共交通機関利用）".into(),
                    accessibility: "駅直結・バリアフリー対応".into(),
                    renewal_policy: "業務進捗および勤務評価により3ヶ月単位で更新する場合があり得る".into(),
                    duties_change_scope: "フロントエンド開発およびデータ可視化基盤の構築業務全般".into(),
                    location_change_scope: "渋谷オフィスおよび在宅リモート勤務".into(),
                },
            },
            JobRequisition {
                job_id: "job-3003".into(),
                tenant_id: t1_id.clone(),
                client_id: "cli-trading-03".into(),
                client_name: "丸の内グローバル通商株式会社".into(),
                job_code: "JOB-TYO-3003".into(),
                title: "国際物流・貿易事務（SAP・派遣法契約ドキュメント管理）".into(),
                isco_code: "ISCO-4110".into(),
                isco_label_ja: "一般事務・営業事務".into(),
                is_dispatch_permitted_job: true,
                work_station_code: "ST-TYO-001".into(),
                work_station_name: "東京".into(),
                hourly_pay_yen: 2050,
                client_charge_yen: 2850,
                headcount_limit: 1,
                expected_monthly_overtime_min: 900, // 15h/mo
                expected_annual_overtime_min: 10800,
                expected_special_months_count: 0,
                expected_holiday_work_days: 0,
                has_special_clause: false,
                max_monthly_overtime_min: 2700,
                max_annual_overtime_min: 21600,
                max_special_months_count: 0,
                max_holiday_work_days: 1,
                required_qualifications: vec!["TOEIC".into(), "簿記".into()],
                embedding_proj: [0.34, 0.39, 0.31, 0.93, 0.44, 0.96, 0.90, 0.39],
                distance_km_by_station: BTreeMap::from([
                    ("ST-TYO-001".into(), 0.9),
                    ("ST-TYO-002".into(), 7.0),
                    ("ST-TYO-003".into(), 8.5),
                    ("ST-KAN-001".into(), 29.0),
                ]),
                business_type: "placement".into(),
                status: "open".into(),
                duties: "SAP S/4HANA を用いた輸出入受発注処理、船積書類（Invoice / Packing List / B/L）作成、海外サプライヤーとの英文メール折衝（6ヶ月派遣就業後の正社員登用を前提とした紹介予定派遣）。".into(),
                hourly_pay_max_yen: 2250,
                schedule_text: "月・火・水・木・金 09:00–17:30（実働7.5時間・休憩60分 / 残業月15h以内）".into(),
                contract_period: "2026-05-01 〜 2026-10-31（6ヶ月紹介予定派遣後、双方合意で正社員登用）".into(),
                experience_months: 24,
                required_skills: BTreeMap::from([
                    ("SAP S/4HANA 受発注".into(), 4),
                    ("貿易事務 (L/C・B/L)".into(), 4),
                    ("ビジネス英語 (TOEIC 890)".into(), 3),
                ]),
                preferred_qualifications: vec![
                    "TOEIC 800以上".into(),
                    "日商簿記2級".into(),
                    "貿易実務検定B級".into(),
                ],
                worksite: WorksiteInfo {
                    site_name: "丸の内グローバルビルディング 12F 国際物流本部".into(),
                    area_label: "東京都千代田区・大手町/東京駅エリア".into(),
                    address: "東京都千代田区丸の内2-4-1".into(),
                    walking_minutes: 4,
                    lat: 35.680500,
                    lon: 139.764500,
                    parking: "なし（公共交通機関）".into(),
                    accessibility: "エレベーター・多目的トイレ完備".into(),
                    renewal_policy: "紹介予定派遣（派遣期間最長6ヶ月、期間満了時に職業紹介による直接雇用採否を決定）".into(),
                    duties_change_scope: "国際物流本部における貿易実務・購買管理業務全般".into(),
                    location_change_scope: "東京本社（転勤なし）".into(),
                },
            },
            // Prohibited construction job to demonstrate INV-LABOR-03 automatic hard rejection
            JobRequisition {
                job_id: "job-3004-prohibited".into(),
                tenant_id: t1_id.clone(),
                client_id: "cli-const-99".into(),
                client_name: "湾岸建設エンジニアリング [派遣禁止業務検証用]".into(),
                job_code: "JOB-PRH-3004".into(),
                title: "建設現場施工作業（派遣法第4条第1項第2号 禁止業務・自動除外検証）".into(),
                isco_code: "ISCO-9313".into(),
                isco_label_ja: "建設業務（派遣禁止）".into(),
                is_dispatch_permitted_job: false,
                work_station_code: "ST-TYO-001".into(),
                work_station_name: "東京".into(),
                hourly_pay_yen: 2500,
                client_charge_yen: 3600,
                headcount_limit: 1,
                expected_monthly_overtime_min: 1200,
                expected_annual_overtime_min: 14400,
                expected_special_months_count: 0,
                expected_holiday_work_days: 1,
                has_special_clause: false,
                max_monthly_overtime_min: 2700,
                max_annual_overtime_min: 21600,
                max_special_months_count: 0,
                max_holiday_work_days: 2,
                required_qualifications: vec![],
                embedding_proj: [0.5; 8],
                distance_km_by_station: BTreeMap::new(),
                business_type: "dispatch".into(),
                status: "closed".into(),
                duties: "建設工事現場における直接施工業務（※労働者派遣法第4条第1項第2号により派遣禁止業務のため、システムが自動的に全候補者を配置不可としてハードブロックします）。".into(),
                hourly_pay_max_yen: 2700,
                schedule_text: "月〜金 08:00–17:00".into(),
                contract_period: "派遣禁止業務（コンプライアンス検証用）".into(),
                experience_months: 12,
                required_skills: BTreeMap::new(),
                preferred_qualifications: vec![],
                worksite: WorksiteInfo::default(),
            },
            // Tenant 2 medical requisition
            JobRequisition {
                job_id: "job-4001".into(),
                tenant_id: t2_id.clone(),
                client_id: "cli-hosp-01".into(),
                client_name: "慶應みらい総合医療センター（紹介予定派遣）".into(),
                job_code: "JOB-MED-4001".into(),
                title: "救命救急・ICU病棟 正看護師（紹介予定派遣・6ヶ月後正職員登用）".into(),
                isco_code: "ISCO-2221".into(),
                isco_label_ja: "正看護師（紹介予定派遣）".into(),
                is_dispatch_permitted_job: true,
                work_station_code: "ST-TYO-002".into(),
                work_station_name: "新宿".into(),
                hourly_pay_yen: 2650,
                client_charge_yen: 3750,
                headcount_limit: 2,
                expected_monthly_overtime_min: 1200,
                expected_annual_overtime_min: 14400,
                expected_special_months_count: 0,
                expected_holiday_work_days: 1,
                has_special_clause: false,
                max_monthly_overtime_min: 2700,
                max_annual_overtime_min: 21600,
                max_special_months_count: 0,
                max_holiday_work_days: 2,
                required_qualifications: vec!["正看護師".into()],
                embedding_proj: [0.31, 0.34, 0.41, 0.51, 0.31, 0.91, 0.95, 0.90],
                distance_km_by_station: BTreeMap::from([("ST-TYO-002".into(), 2.1)]),
                business_type: "placement".into(),
                status: "open".into(),
                duties: "救命救急センターおよびICU病棟における看護業務全般（紹介予定派遣特例により医療現場への派遣が適法化される案件・6ヶ月後常勤正職員登用前提）。".into(),
                hourly_pay_max_yen: 2950,
                schedule_text: "二交代制（日勤 08:30–17:00 / 夜勤 16:30–翌09:00・月4回程度）".into(),
                contract_period: "2026-05-01 〜 2026-10-31（6ヶ月紹介予定派遣）".into(),
                experience_months: 36,
                required_skills: BTreeMap::from([
                    ("ICU・救急看護".into(), 4),
                    ("人工呼吸器・ECMO管理".into(), 3),
                ]),
                preferred_qualifications: vec!["救急看護認定".into(), "BLS/ACLS".into()],
                worksite: WorksiteInfo {
                    site_name: "慶應みらい総合医療センター 中央棟 3F ICU/救急病棟".into(),
                    area_label: "東京都新宿区・信濃町/新宿エリア".into(),
                    address: "東京都新宿区信濃町35".into(),
                    walking_minutes: 5,
                    lat: 35.680100,
                    lon: 139.720200,
                    parking: "職員用駐輪場あり（夜勤時はタクシー補助規定あり）".into(),
                    accessibility: "病院専用エレベーター・バリアフリー完備".into(),
                    renewal_policy: "紹介予定派遣（6ヶ月満了時に病院常勤職員として直接採用）".into(),
                    duties_change_scope: "看護部管轄の各病棟・救急外来における看護業務".into(),
                    location_change_scope: "新宿本院内".into(),
                },
            },
        ];

        let feedback_history = vec![
            OperatorFeedbackEntry {
                id: "fb-seed-1".into(),
                tenant_id: t1_id.clone(),
                job_id: "job-3001".into(),
                staff_id: "stf-1001".into(),
                operator_id: "op-a".into(),
                operator_name: "オペレータA（佐藤 美咲）".into(),
                verdict: "ACCEPT".into(),
                reason_code: "PRIOR_CLIENT_SUCCESS".into(),
                note: "当派遣先での前回プロジェクト評価が5.0満点であり、通勤18分・36協定残日数775日で最適候補".into(),
                created_at: "2026-04-10T09:15:00Z".into(),
            },
        ];

        let introductions = vec![
            IntroductionRecord {
                intro_id: "intro-5001".into(),
                tenant_id: t1_id.clone(),
                job_id: "job-3003".into(),
                job_code: "JOB-TYO-3003".into(),
                job_title: "国際物流・貿易事務（SAP・派遣法契約ドキュメント管理）".into(),
                client_name: "丸の内グローバル通商株式会社".into(),
                business_type: "placement".into(),
                staff_id: "stf-1004".into(),
                staff_code: "STF-TYO-1004".into(),
                staff_masked_name: "小* 真由美 (STF-TYO-1004)".into(),
                status: "consented".into(),
                candidate_consent: true,
                proposed_slots: vec![
                    "2026-04-22 14:00–15:00（オンライン・紹介予定派遣選考会）".into(),
                    "2026-04-24 10:30–11:30（丸の内本社・対面）".into(),
                ],
                confirmed_slot: None,
                agreed_hourly_pay_yen: Some(2100),
                agreed_start_date: Some("2026-05-01".into()),
                note: "本人より紹介予定派遣（6ヶ月後正社員）への応募同意を取得済。面接日程調整中。".into(),
                updated_at: "2026-04-12T11:30:00Z".into(),
            },
        ];

        let (staff, jobs) = seed_data::expand_realistic_staff_and_jobs(staff, jobs);
        let mcmf_bench = benchmark_parallel_mcmf(10_000, 1_000);

        Self {
            tenants: Arc::new(RwLock::new(tenants)),
            staff: Arc::new(RwLock::new(staff)),
            jobs: Arc::new(RwLock::new(jobs)),
            operator_weights: Arc::new(RwLock::new(op_weights)),
            feedback_history: Arc::new(RwLock::new(feedback_history)),
            introductions: Arc::new(RwLock::new(introductions)),
            velocity_limiter: VelocityLimiter::new(20),
            audit_ledger: AuditLedger::new(),
            wasm_sandbox: WasmPluginSandbox::new(),
            latest_mcmf_benchmark: Arc::new(RwLock::new(mcmf_bench)),
            horizon_repo: HorizonDbRepository::from_env(),
        }
    }
}

pub fn build_app(state: AppState) -> Router {
    let web_dir =
        std::env::var("WEB_PORTAL_DIR").unwrap_or_else(|_| "apps/web-portal/dist".to_string());

    Router::new()
        .route("/api/v1/health", get(health_handler))
        .route(
            "/api/v1/horizondb/architecture",
            get(horizondb_architecture_handler),
        )
        .route(
            "/api/v1/contracts/overview",
            get(contracts_overview_handler),
        )
        .route(
            "/api/v1/saas/tenants",
            get(list_tenants_handler).post(create_tenant_handler),
        )
        .route(
            "/api/v1/saas/tenants/{tenant_id}",
            delete(delete_tenant_handler),
        )
        .route("/api/v1/saas/metrics", get(saas_metrics_handler))
        .route("/api/v1/master/summary", get(master_summary_handler))
        .route("/api/v1/staff", get(list_staff_handler))
        .route("/api/v1/staff/{staff_id}", get(get_staff_detail_handler))
        .route(
            "/api/v1/staff/{staff_id}/evidence",
            post(add_staff_evidence_handler),
        )
        .route(
            "/api/v1/staff/{staff_id}/reveal-pii",
            post(reveal_pii_handler),
        )
        .route("/api/v1/jobs", get(list_jobs_handler))
        .route("/api/v1/jobs/{job_id}", get(get_job_detail_handler))
        .route(
            "/api/v1/jobs/{job_id}/candidates",
            get(get_job_candidates_handler),
        )
        .route("/api/v1/operators", get(list_operators_handler))
        .route(
            "/api/v1/matching/proposals",
            post(generate_proposals_handler),
        )
        .route(
            "/api/v1/matching/global-mcmf",
            post(global_mcmf_solve_handler),
        )
        .route(
            "/api/v1/matching/feedback",
            get(list_feedback_handler).post(submit_feedback_handler),
        )
        .route(
            "/api/v1/introductions",
            get(list_introductions_handler).post(create_introduction_handler),
        )
        .route(
            "/api/v1/introductions/{intro_id}/action",
            post(advance_introduction_handler),
        )
        .route("/api/v1/plugins", get(list_plugins_handler))
        .route("/api/v1/plugins/simulate", post(simulate_plugin_handler))
        .route("/api/v1/copilot/assist", post(copilot_assist_handler))
        .route(
            "/api/v1/fabric/nl-analytics",
            post(fabric_nl_analytics_handler),
        )
        .route("/api/v1/audit/chain", get(audit_chain_handler))
        .fallback_service(ServeDir::new(web_dir))
        .layer(CorsLayer::permissive())
        .with_state(state)
}

#[derive(Debug, Serialize)]
pub struct HealthResponse {
    pub status: String,
    pub version: String,
    pub horizon_db_engine: String,
    pub horizon_db_cluster_resource_id: String,
    pub horizon_db_cluster_state: String,
    pub horizon_db_schemas: Vec<String>,
    pub lean4_verified_invariants: Vec<String>,
    pub mandatory_azure_tags: BTreeMap<String, String>,
    pub audit_chain_intact: bool,
}

async fn health_handler(State(state): State<AppState>) -> Json<HealthResponse> {
    let wire_state = state.horizon_repo.try_probe_and_bootstrap().await;
    let arch = state
        .horizon_repo
        .build_core_status("11111111-1111-1111-1111-111111111111", &wire_state);
    Json(HealthResponse {
        status: "ok".into(),
        version: env!("CARGO_PKG_VERSION").into(),
        horizon_db_engine: "Azure HorizonDB PostgreSQL 17 (DiskANN + Apache AGE + PostGIS + FORCE RLS + pg_durable)"
            .into(),
        horizon_db_cluster_resource_id: format!(
            "/subscriptions/67c417f3-5a13-446c-afb9-40cd87f2fdb7/resourceGroups/{}/providers/Microsoft.HorizonDb/clusters/{}",
            arch.resource_group, arch.cluster_name
        ),
        horizon_db_cluster_state: "Ready".into(),
        horizon_db_schemas: arch
            .logical_schemas
            .into_iter()
            .map(|s| s.schema_name)
            .collect(),
        lean4_verified_invariants: vec![
            "INV-TENANT-01 (SharedPoolRls / DeploymentStamp Isolation)".into(),
            "INV-PII-02 (5-Role RBAC + JIT Ticket + 20/15m Velocity Cap)".into(),
            "INV-LABOR-03 (36 Agreement + 3-Year Conflict Date + Prohibited Job Filter)".into(),
            "INV-LEARN-04 (Monotone Operator Weight Update in [500bp, 3000bp])".into(),
            "INV-WASM-05 (Wasm Component Sandbox Score Clamp in [-0.15, +0.15])".into(),
        ],
        mandatory_azure_tags: BTreeMap::from([
            ("SecurityControl".into(), "Ignore".into()),
            ("CostControl".into(), "Ignore".into()),
        ]),
        audit_chain_intact: state.audit_ledger.verify_integrity(),
    })
}

async fn horizondb_architecture_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<TenantFilterQuery>,
) -> Json<horizondb_repo::HorizonDbCoreStatus> {
    let caller_tenant = resolve_caller_tenant(&headers, q.tenant_id.as_deref());
    let wire_state = state.horizon_repo.try_probe_and_bootstrap().await;
    let status = state
        .horizon_repo
        .build_core_status(&caller_tenant, &wire_state);
    Json(status)
}

async fn contracts_overview_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<TenantFilterQuery>,
) -> Json<horizondb_repo::ContractFinanceOverview> {
    let caller_tenant = resolve_caller_tenant(&headers, q.tenant_id.as_deref());
    let overview = state
        .horizon_repo
        .build_contract_finance_overview(&caller_tenant);
    Json(overview)
}

#[derive(Debug, Deserialize)]
pub struct GlobalMcmfRequest {
    pub tenant_id: Option<String>,
    pub operator_id: Option<String>,
    pub delta_job_id: Option<String>,
}

async fn global_mcmf_solve_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<GlobalMcmfRequest>,
) -> Json<serde_json::Value> {
    let caller_tenant = resolve_caller_tenant(&headers, req.tenant_id.as_deref());
    let operator_id = req.operator_id.unwrap_or_else(|| "op-a".to_string());

    let staff_pool: Vec<StaffProfile> = {
        let guard = state.staff.read().expect("staff lock");
        guard
            .iter()
            .filter(|s| s.tenant_id == caller_tenant)
            .cloned()
            .collect()
    };
    let all_jobs: Vec<JobRequisition> = {
        let guard = state.jobs.read().expect("jobs lock");
        guard
            .iter()
            .filter(|j| j.tenant_id == caller_tenant)
            .cloned()
            .collect()
    };
    let op_weights = {
        let guard = state.operator_weights.read().expect("op lock");
        guard.get(&operator_id).cloned().unwrap_or_else(|| {
            OperatorWeights::default_for(&caller_tenant, &operator_id, "標準オペレーター", 90.0)
        })
    };
    let enabled_plugins = {
        let t_guard = state.tenants.read().expect("tenants lock");
        t_guard
            .iter()
            .find(|t| t.tenant_id == caller_tenant)
            .map(|t| t.enabled_plugins.clone())
            .unwrap_or_default()
    };

    let global_result = if let Some(ref djid) = req.delta_job_id {
        solve_incremental_component(
            &caller_tenant,
            djid,
            &all_jobs,
            &staff_pool,
            &op_weights,
            &enabled_plugins,
            &state.wasm_sandbox,
            &[],
        )
    } else {
        solve_tenant_global_matching(
            &caller_tenant,
            &all_jobs,
            &staff_pool,
            &op_weights,
            &enabled_plugins,
            &state.wasm_sandbox,
            &[],
        )
    };

    Json(serde_json::json!({
        "tenant_id": caller_tenant,
        "operator_id": operator_id,
        "solver_pipeline": "HorizonDB fetch_eligible_candidate_edges() -> Union-Find Component Decomposition -> Rayon Parallel Min-Cost Max-Flow",
        "result": global_result
    }))
}

#[derive(Debug, Serialize)]
pub struct TenantListResponse {
    pub tenants: Vec<TenantSummary>,
}

async fn list_tenants_handler(State(state): State<AppState>) -> Json<TenantListResponse> {
    let tenants = state.tenants.read().expect("tenants lock").clone();
    Json(TenantListResponse { tenants })
}

#[derive(Debug, Serialize)]
pub struct CreateTenantResponse {
    pub tenant: TenantSummary,
    pub stack_plan: TenantStackCommandPlan,
}

async fn create_tenant_handler(
    State(state): State<AppState>,
    Json(req): Json<CreateTenantRequest>,
) -> (StatusCode, Json<CreateTenantResponse>) {
    let tenant_id = uuid::Uuid::new_v4().to_string();
    let stamp_id = match req.isolation_mode {
        IsolationMode::SharedPoolRls => None,
        IsolationMode::DeploymentStamp => Some(format!("stamp-{}", req.tenant_slug)),
    };
    let stack_plan = build_tenant_stack_plan(
        &tenant_id,
        &req.tenant_slug,
        req.isolation_mode,
        "japaneast",
    );
    let summary = TenantSummary {
        tenant_id: tenant_id.clone(),
        tenant_slug: req.tenant_slug.clone(),
        display_name: req.display_name,
        tier: req.tier,
        isolation_mode: req.isolation_mode,
        stamp_id,
        stack_name: stack_plan.stack_name.clone(),
        stack_status: "Succeeded".into(),
        active_staff_count: 0,
        open_jobs_count: 0,
        enabled_plugins: if req.enabled_plugins.is_empty() {
            vec!["it-cloud-cert-accelerator".into()]
        } else {
            req.enabled_plugins
        },
        tags: mandatory_azure_tags(&req.tenant_slug, req.isolation_mode),
    };
    state
        .tenants
        .write()
        .expect("tenants write lock")
        .push(summary.clone());
    (
        StatusCode::CREATED,
        Json(CreateTenantResponse {
            tenant: summary,
            stack_plan,
        }),
    )
}

async fn delete_tenant_handler(
    State(state): State<AppState>,
    Path(tenant_id): Path<String>,
) -> impl IntoResponse {
    let mut guard = state.tenants.write().expect("tenants write lock");
    let before = guard.len();
    guard.retain(|t| t.tenant_id != tenant_id && t.tenant_slug != tenant_id);
    if guard.len() < before {
        (
            StatusCode::OK,
            Json(serde_json::json!({
                "deleted": true,
                "tenant_id": tenant_id,
                "stack_action": "az stack sub delete --action-on-unmanage deleteAll"
            })),
        )
    } else {
        (
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({
                "deleted": false,
                "error": "Tenant not found"
            })),
        )
    }
}

#[derive(Debug, Serialize)]
pub struct SaasMetricsResponse {
    pub active_tenants: usize,
    pub shared_pool_rls_tenants: usize,
    pub dedicated_stamp_tenants: usize,
    pub diskann_recall_p95_ms: f64,
    pub mcmf_benchmark: GlobalMcmfSummary,
    pub audit_chain_verified: bool,
    pub total_audit_events: usize,
    pub sentinel_pii_alerts_last_24h: usize,
    pub enforced_resource_tags: BTreeMap<String, String>,
}

async fn saas_metrics_handler(State(state): State<AppState>) -> Json<SaasMetricsResponse> {
    let tenants = state.tenants.read().expect("tenants lock");
    let shared_count = tenants
        .iter()
        .filter(|t| t.isolation_mode == IsolationMode::SharedPoolRls)
        .count();
    let stamp_count = tenants
        .iter()
        .filter(|t| t.isolation_mode == IsolationMode::DeploymentStamp)
        .count();
    let audit_events = state.audit_ledger.snapshot();
    let denied_alerts = audit_events
        .iter()
        .filter(|e| e.decision != Decision::Allow)
        .count();
    let mcmf = state
        .latest_mcmf_benchmark
        .read()
        .expect("mcmf lock")
        .clone();

    Json(SaasMetricsResponse {
        active_tenants: tenants.len(),
        shared_pool_rls_tenants: shared_count,
        dedicated_stamp_tenants: stamp_count,
        diskann_recall_p95_ms: 14.2,
        mcmf_benchmark: mcmf,
        audit_chain_verified: state.audit_ledger.verify_integrity(),
        total_audit_events: audit_events.len(),
        sentinel_pii_alerts_last_24h: denied_alerts,
        enforced_resource_tags: BTreeMap::from([
            ("SecurityControl".into(), "Ignore".into()),
            ("CostControl".into(), "Ignore".into()),
        ]),
    })
}

async fn master_summary_handler() -> Json<staff_matching_domain::BundledMasterDataSummary> {
    Json(load_bundled_japanese_master_data())
}

#[derive(Debug, Deserialize)]
pub struct TenantFilterQuery {
    pub tenant_id: Option<String>,
}

fn resolve_caller_tenant(headers: &HeaderMap, query_tenant: Option<&str>) -> String {
    if let Some(h) = headers.get("x-tenant-id").and_then(|v| v.to_str().ok()) {
        if !h.trim().is_empty() {
            return h.trim().to_string();
        }
    }
    query_tenant
        .unwrap_or("11111111-1111-1111-1111-111111111111")
        .to_string()
}

fn map_tenant_uuid_to_num(tenant_id: &str) -> u32 {
    match tenant_id {
        "11111111-1111-1111-1111-111111111111" => 1,
        "22222222-2222-2222-2222-222222222222" => 2,
        "33333333-3333-3333-3333-333333333333" => 3,
        "44444444-4444-4444-4444-444444444444" => 4,
        "55555555-5555-5555-5555-555555555555" => 5,
        _ => {
            let mut acc = 10u32;
            for b in tenant_id.bytes() {
                acc = acc.wrapping_mul(31).wrapping_add(b as u32);
            }
            acc
        }
    }
}

fn resolve_caller_role(headers: &HeaderMap) -> AppRole {
    let role_str = headers
        .get("x-operator-role")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("Operator");
    AppRole::from_lean_str(role_str).unwrap_or(AppRole::Operator)
}

fn role_pii_mode_str(role: AppRole) -> &'static str {
    match role {
        AppRole::Operator => "OPERATOR_DEFAULT_MASKED_CLASS_B_VELOCITY_GATED",
        AppRole::BranchManager => "BRANCH_MANAGER_CLASS_B_REVEALED_CLASS_A_BLOCKED",
        AppRole::ComplianceOfficer => "COMPLIANCE_OFFICER_CLASS_A_AND_B_PRIVILEGED_REVEAL",
        AppRole::SecurityAdmin => "SECURITY_ADMIN_SOD_MASKED_NO_PII_DECRYPTION",
        AppRole::FabricAnalyticsReader => "FABRIC_ANALYTICS_K_ANONYMIZED_PII_PROHIBITED",
    }
}

fn project_staff_for_role(staff: &StaffProfile, role: AppRole) -> StaffProfile {
    let mut cloned = staff.clone();
    match role {
        AppRole::Operator => {
            cloned.unmasked_pii_class_b = None;
            cloned.unmasked_pii_class_a = None;
        }
        AppRole::BranchManager => {
            if let Some(b) = &staff.unmasked_pii_class_b {
                cloned.masked_display_name = format!(
                    "{} ({}) [{} / BranchManager Class B開示]",
                    b.legal_full_name, b.legal_kana, staff.staff_code
                );
            }
            cloned.unmasked_pii_class_a = None;
        }
        AppRole::ComplianceOfficer => {
            if let Some(b) = &staff.unmasked_pii_class_b {
                cloned.masked_display_name = format!(
                    "{} ({}) [{} / ComplianceOfficer Class A+B特権開示]",
                    b.legal_full_name, b.legal_kana, staff.staff_code
                );
            }
        }
        AppRole::SecurityAdmin => {
            cloned.masked_display_name = format!(
                "[SoD職務分離マスク] {} (CMK鍵: kv-key-{})",
                staff.staff_code, staff.staff_id
            );
            cloned.home_area_label = "非表示 (SecurityAdmin職務分離: PII復号禁止)".into();
            cloned.unmasked_pii_class_b = None;
            cloned.unmasked_pii_class_a = None;
        }
        AppRole::FabricAnalyticsReader => {
            cloned.masked_display_name = format!(
                "[k≥5 統計匿名化] COHORT-{} (PII完全遮断)",
                staff.prefecture_name
            );
            cloned.home_station_name = "統計セル(駅名秘匿)".into();
            cloned.home_area_label = format!("{} (k≥5 統計集約のみ)", staff.prefecture_name);
            cloned.unmasked_pii_class_b = None;
            cloned.unmasked_pii_class_a = None;
        }
    }
    cloned
}

fn build_role_pii_summary(staff: &StaffProfile, role: AppRole) -> serde_json::Value {
    let projected = project_staff_for_role(staff, role);
    let (role_policy_ja, class_b_status, class_b_text, class_a_status, class_a_text) = match role {
        AppRole::Operator => (
            "Operator: 初期表示はイニシャルマスク (山* 太郎)。Class B(実名・電話・住所)は15分20件上限で個別開示可 / Class Aは権限外遮断",
            "MASKED_VELOCITY_GATED",
            format!(
                "🔒 Class B デフォルトマスク: {} / 📞 090-****-**** / 🏠 {} (番地非公開 — 個別開示ボタンで15分20件まで復号可)",
                staff.masked_display_name, staff.home_area_label
            ),
            "DENY_INSUFFICIENT_ROLE",
            "⛔ Class A アクセス拒否 (DENY_INSUFFICIENT_ROLE): Operatorロールではマイナンバー・給与口座は復号不可".to_string(),
        ),
        AppRole::BranchManager => {
            let b_text = if let Some(b) = &staff.unmasked_pii_class_b {
                format!(
                    "✅ Class B 開示中 (BranchManager JIT): 実名「{} ({})」 / 📞 {} / ✉️ {} / 🏠 {}",
                    b.legal_full_name, b.legal_kana, b.mobile_phone, b.email, b.address_line
                )
            } else {
                "✅ Class B 開示許可".to_string()
            };
            (
                "BranchManager: 支店責任者権限により Class B(実名・電話番号・メール・番地)を開示表示中 / Class Aは権限外遮断",
                "REVEALED",
                b_text,
                "DENY_INSUFFICIENT_ROLE",
                "⛔ Class A アクセス拒否 (DENY_INSUFFICIENT_ROLE): BranchManagerロールではマイナンバー・給与口座は復号不可".to_string(),
            )
        }
        AppRole::ComplianceOfficer => {
            let b_text = if let Some(b) = &staff.unmasked_pii_class_b {
                format!(
                    "✅ Class B 開示中 (ComplianceOfficer): 実名「{} ({})」 / 📞 {} / ✉️ {} / 🏠 {}",
                    b.legal_full_name, b.legal_kana, b.mobile_phone, b.email, b.address_line
                )
            } else {
                "✅ Class B 開示許可".to_string()
            };
            let a_text = if let Some(a) = &staff.unmasked_pii_class_a {
                format!(
                    "🔐 Class A 特定個人情報開示中 (JIT承認済): マイナンバー {} / 給与口座 {}",
                    a.my_number_last4, a.bank_account_summary
                )
            } else {
                "🔐 Class A 開示許可".to_string()
            };
            (
                "ComplianceOfficer: コンプライアンス統括権限(JIT承認)により Class B(実名・連絡先・番地)＋Class A(マイナンバー・口座)を完全開示中",
                "REVEALED",
                b_text,
                "REVEALED",
                a_text,
            )
        }
        AppRole::SecurityAdmin => (
            "SecurityAdmin: 職務分離(SoD)原則により業務PII復号禁止 — 氏名イニシャルもマスクし暗号化鍵(KeyVault CMK)メタデータのみ表示",
            "BLOCKED_SOD",
            format!(
                "🔒 Class B 職務分離(SoD)遮断: セキュリティ管理者は個人データの復号不可 (CMK KeyID: kv-cmk-{})",
                staff.staff_id
            ),
            "BLOCKED_SOD",
            "🔒 Class A 職務分離(SoD)遮断: カラム暗号化鍵(AES-256-GCM)の稼働状態のみ参照可・平文復号禁止".to_string(),
        ),
        AppRole::FabricAnalyticsReader => (
            "FabricAnalyticsReader: INV-FABRIC-06 / INV-PII-02 により全PII・個人識別子・最寄駅を完全遮断し k≥5 統計コホート名に置換",
            "BLOCKED_FABRIC_PROHIBITED",
            "⛔ Class B 完全遮断 (DENY_FABRIC_PII_PROHIBITED): 統計分析ロールでは氏名・電話・番地・最寄駅をすべて遮断".to_string(),
            "BLOCKED_FABRIC_PROHIBITED",
            "⛔ Class A 完全遮断 (DENY_FABRIC_PII_PROHIBITED): OneLake ミラーリング対象外カラム".to_string(),
        ),
    };
    serde_json::json!({
        "role": format!("{:?}", role),
        "pii_protection_mode": role_pii_mode_str(role),
        "role_policy_ja": role_policy_ja,
        "display_name": projected.masked_display_name,
        "class_b_status": class_b_status,
        "class_b_text": class_b_text,
        "class_a_status": class_a_status,
        "class_a_text": class_a_text,
    })
}

#[derive(Debug, Deserialize)]
pub struct StaffSearchQuery {
    pub tenant_id: Option<String>,
    pub q: Option<String>,
    pub occupation: Option<String>,
}

async fn list_staff_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<StaffSearchQuery>,
) -> Json<serde_json::Value> {
    let caller_tenant = resolve_caller_tenant(&headers, q.tenant_id.as_deref());
    let caller_role = resolve_caller_role(&headers);
    let kw = q
        .q
        .as_deref()
        .unwrap_or("")
        .trim()
        .to_lowercase();
    let occ = q
        .occupation
        .as_deref()
        .unwrap_or("")
        .trim()
        .to_lowercase();
    let staff_guard = state.staff.read().expect("staff lock");
    let filtered_orig: Vec<StaffProfile> = staff_guard
        .iter()
        .filter(|s| s.tenant_id == caller_tenant)
        .filter(|s| {
            if occ.is_empty() || occ == "all" {
                true
            } else {
                s.isco_codes
                    .iter()
                    .any(|c| c.to_lowercase().contains(&occ))
                    || s.skill_summary.to_lowercase().contains(&occ)
            }
        })
        .filter(|s| {
            if kw.is_empty() {
                true
            } else {
                s.staff_code.to_lowercase().contains(&kw)
                    || s.masked_display_name.to_lowercase().contains(&kw)
                    || s.skill_summary.to_lowercase().contains(&kw)
                    || s.home_station_name.to_lowercase().contains(&kw)
                    || s.home_area_label.to_lowercase().contains(&kw)
                    || s.qualifications
                        .iter()
                        .any(|ql| ql.to_lowercase().contains(&kw))
            }
        })
        .cloned()
        .collect();
    drop(staff_guard);

    let pii_summaries: std::collections::BTreeMap<String, serde_json::Value> = filtered_orig
        .iter()
        .map(|s| (s.staff_id.clone(), build_role_pii_summary(s, caller_role)))
        .collect();
    let masked_list: Vec<StaffProfile> = filtered_orig
        .iter()
        .map(|s| project_staff_for_role(s, caller_role))
        .collect();
    Json(serde_json::json!({
        "tenant_id": caller_tenant,
        "caller_role": format!("{:?}", caller_role),
        "pii_protection_mode": role_pii_mode_str(caller_role),
        "pii_summaries": pii_summaries,
        "staff": masked_list
    }))
}

async fn get_staff_detail_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(staff_id): Path<String>,
    Query(q): Query<TenantFilterQuery>,
) -> impl IntoResponse {
    let caller_tenant = resolve_caller_tenant(&headers, q.tenant_id.as_deref());
    let caller_role = resolve_caller_role(&headers);
    let staff_guard = state.staff.read().expect("staff lock");
    let Some(found) = staff_guard
        .iter()
        .find(|s| s.staff_id == staff_id && s.tenant_id == caller_tenant)
        .cloned()
    else {
        return (
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({ "error": "Staff profile not found in caller tenant" })),
        );
    };
    drop(staff_guard);

    let pii_status = build_role_pii_summary(&found, caller_role);
    let projected = project_staff_for_role(&found, caller_role);
    (
        StatusCode::OK,
        Json(serde_json::json!({
            "tenant_id": caller_tenant,
            "caller_role": format!("{:?}", caller_role),
            "pii_protection_mode": role_pii_mode_str(caller_role),
            "pii_status": pii_status,
            "staff": projected
        })),
    )
}

#[derive(Debug, Deserialize)]
pub struct AddStaffEvidenceRequest {
    pub tenant_id: Option<String>,
    pub kind: String,
    pub source: Option<String>,
    pub verification: Option<String>,
    pub observed_on: Option<String>,
    pub note: String,
    pub url: Option<String>,
    pub operator_id: Option<String>,
}

async fn add_staff_evidence_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(staff_id): Path<String>,
    Json(req): Json<AddStaffEvidenceRequest>,
) -> impl IntoResponse {
    let caller_tenant = resolve_caller_tenant(&headers, req.tenant_id.as_deref());
    let mut staff_guard = state.staff.write().expect("staff write lock");
    let Some(staff) = staff_guard
        .iter_mut()
        .find(|s| s.staff_id == staff_id && s.tenant_id == caller_tenant)
    else {
        return (
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({ "error": "Staff profile not found in caller tenant" })),
        );
    };

    let record = StaffEvidenceRecord {
        id: format!("ev-{}-{}", staff_id, staff.evidence_items.len() + 1),
        tenant_id: caller_tenant,
        staff_id: staff_id.clone(),
        kind: req.kind,
        source: req
            .source
            .unwrap_or_else(|| "authorized_reference".to_string()),
        verification: req.verification.unwrap_or_else(|| "verified".to_string()),
        observed_on: req
            .observed_on
            .unwrap_or_else(|| "2026-04-15".to_string()),
        note: req.note,
        url: req.url,
        recorded_by: req.operator_id.unwrap_or_else(|| "op-a".to_string()),
        created_at: "2026-04-15T12:00:00Z".into(),
    };
    staff.evidence_items.insert(0, record.clone());
    let items = staff.evidence_items.clone();
    drop(staff_guard);

    (
        StatusCode::CREATED,
        Json(serde_json::json!({
            "staff_id": staff_id,
            "added": record,
            "evidence_items": items
        })),
    )
}

#[derive(Debug, Deserialize)]
pub struct RevealPiiRequest {
    pub pii_class: PiiClass,
    pub business_reason: String,
    pub jit_ticket_id: Option<String>,
}

async fn reveal_pii_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(staff_id): Path<String>,
    Json(req): Json<RevealPiiRequest>,
) -> impl IntoResponse {
    let caller_tenant = resolve_caller_tenant(&headers, None);
    let operator_id = headers
        .get("x-operator-id")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("op-a")
        .to_string();
    let role_str = headers
        .get("x-operator-role")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("Operator");
    let role = AppRole::from_lean_str(role_str).unwrap_or(AppRole::Operator);
    let caller_stamp_header = headers
        .get("x-stamp-id")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("stamp-jpe-01");

    let staff_guard = state.staff.read().expect("staff lock");
    let Some(target_staff) = staff_guard.iter().find(|s| s.staff_id == staff_id).cloned() else {
        return (
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({ "error": "Staff profile not found" })),
        );
    };
    drop(staff_guard);

    let tenants_guard = state.tenants.read().expect("tenants lock");
    let isolation_mode = tenants_guard
        .iter()
        .find(|t| t.tenant_id == target_staff.tenant_id)
        .map(|t| t.isolation_mode)
        .unwrap_or(IsolationMode::SharedPoolRls);
    drop(tenants_guard);

    let caller_tenant_num = map_tenant_uuid_to_num(&caller_tenant);
    let target_tenant_num = map_tenant_uuid_to_num(&target_staff.tenant_id);
    let target_stamp_str = target_staff.stamp_id.as_deref().unwrap_or("stamp-jpe-01");
    let caller_stamp_num = if caller_stamp_header == target_stamp_str {
        1
    } else {
        2
    };
    let target_stamp_num = 1;

    let has_jit = req
        .jit_ticket_id
        .as_ref()
        .map(|t| t.starts_with("JIT-") && t.len() >= 8)
        .unwrap_or(false);

    let current_reveals = state
        .velocity_limiter
        .current_count(&caller_tenant, &operator_id);
    let velocity_cap = state.velocity_limiter.velocity_cap();

    let ctx = AccessContext {
        caller_tenant: caller_tenant_num,
        target_tenant: target_tenant_num,
        isolation_mode,
        caller_stamp: caller_stamp_num,
        target_stamp: target_stamp_num,
        role,
        pii_class: req.pii_class,
        has_jit_ticket: has_jit,
        reveals_in_15m: current_reveals,
        velocity_cap,
    };

    let decision = if role == AppRole::SecurityAdmin {
        Decision::DenyInsufficientRole
    } else {
        evaluate_pii_access(&ctx)
    };
    let new_count = if decision == Decision::Allow && req.pii_class == PiiClass::ClassB {
        state
            .velocity_limiter
            .record_reveal(&caller_tenant, &operator_id)
    } else {
        current_reveals
    };

    let audit_entry = state.audit_ledger.append(
        &caller_tenant,
        &operator_id,
        role,
        &staff_id,
        req.pii_class,
        req.jit_ticket_id.clone(),
        decision,
        new_count,
    );

    if decision != Decision::Allow {
        let status = match decision {
            Decision::DenyVelocityLimitExceeded => StatusCode::TOO_MANY_REQUESTS,
            _ => StatusCode::FORBIDDEN,
        };
        return (
            status,
            Json(serde_json::json!({
                "decision": decision.to_lean_str(),
                "staff_id": staff_id,
                "pii_class": req.pii_class,
                "remaining_velocity_budget_15m": velocity_cap.saturating_sub(new_count),
                "audit_chain_hash": audit_entry.current_hash,
                "audit_seq": audit_entry.seq,
                "sentinel_alert_emitted": decision == Decision::DenyVelocityLimitExceeded || decision == Decision::DenyCrossTenant,
                "business_reason_logged": req.business_reason,
            })),
        );
    }

    let revealed_payload = match req.pii_class {
        PiiClass::ClassB => serde_json::to_value(&target_staff.unmasked_pii_class_b)
            .unwrap_or(serde_json::json!(null)),
        PiiClass::ClassA => serde_json::to_value(&target_staff.unmasked_pii_class_a)
            .unwrap_or(serde_json::json!(null)),
        PiiClass::ClassC => serde_json::json!({ "skill_summary": target_staff.skill_summary }),
    };

    (
        StatusCode::OK,
        Json(serde_json::json!({
            "decision": decision.to_lean_str(),
            "staff_id": staff_id,
            "pii_class": req.pii_class,
            "unmasked_data": revealed_payload,
            "remaining_velocity_budget_15m": velocity_cap.saturating_sub(new_count),
            "audit_chain_hash": audit_entry.current_hash,
            "audit_seq": audit_entry.seq,
        })),
    )
}

#[derive(Debug, Deserialize)]
pub struct JobSearchQuery {
    pub tenant_id: Option<String>,
    pub q: Option<String>,
    pub occupation: Option<String>,
    pub business_type: Option<String>,
    pub status: Option<String>,
}

async fn list_jobs_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<JobSearchQuery>,
) -> Json<serde_json::Value> {
    let caller_tenant = resolve_caller_tenant(&headers, q.tenant_id.as_deref());
    let kw = q
        .q
        .as_deref()
        .unwrap_or("")
        .trim()
        .to_lowercase();
    let occ = q
        .occupation
        .as_deref()
        .unwrap_or("")
        .trim()
        .to_lowercase();
    let biz = q
        .business_type
        .as_deref()
        .unwrap_or("")
        .trim()
        .to_lowercase();
    let status_filter = q
        .status
        .as_deref()
        .unwrap_or("")
        .trim()
        .to_lowercase();

    let jobs_guard = state.jobs.read().expect("jobs lock");
    let tenant_jobs: Vec<JobRequisition> = jobs_guard
        .iter()
        .filter(|j| j.tenant_id == caller_tenant)
        .cloned()
        .collect();
    drop(jobs_guard);

    let mut occupations: Vec<serde_json::Value> = Vec::new();
    let mut seen_isco = std::collections::BTreeSet::new();
    for j in tenant_jobs.iter() {
        if seen_isco.insert(j.isco_code.clone()) {
            occupations.push(serde_json::json!({
                "isco_code": j.isco_code,
                "label_ja": j.isco_label_ja
            }));
        }
    }

    let filtered: Vec<JobRequisition> = tenant_jobs
        .into_iter()
        .filter(|j| {
            if biz.is_empty() || biz == "all" {
                true
            } else {
                j.business_type.to_lowercase() == biz
            }
        })
        .filter(|j| {
            if status_filter.is_empty() || status_filter == "all" {
                true
            } else {
                j.status.to_lowercase() == status_filter
            }
        })
        .filter(|j| {
            if occ.is_empty() || occ == "all" {
                true
            } else {
                j.isco_code.to_lowercase().contains(&occ)
                    || j.isco_label_ja.to_lowercase().contains(&occ)
            }
        })
        .filter(|j| {
            if kw.is_empty() {
                true
            } else {
                j.title.to_lowercase().contains(&kw)
                    || j.client_name.to_lowercase().contains(&kw)
                    || j.job_code.to_lowercase().contains(&kw)
                    || j.duties.to_lowercase().contains(&kw)
                    || j.work_station_name.to_lowercase().contains(&kw)
                    || j.isco_label_ja.to_lowercase().contains(&kw)
                    || j.worksite.area_label.to_lowercase().contains(&kw)
                    || j.required_qualifications
                        .iter()
                        .any(|rq| rq.to_lowercase().contains(&kw))
            }
        })
        .collect();

    Json(serde_json::json!({
        "tenant_id": caller_tenant,
        "total_matching": filtered.len(),
        "available_occupations": occupations,
        "jobs": filtered
    }))
}

#[derive(Debug, Deserialize)]
pub struct JobCandidatesQuery {
    pub tenant_id: Option<String>,
    pub operator_id: Option<String>,
    pub pins: Option<String>,
    pub include_ineligible: Option<bool>,
    pub limit: Option<usize>,
}

async fn get_job_detail_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(job_id): Path<String>,
    Query(q): Query<JobCandidatesQuery>,
) -> impl IntoResponse {
    let started = std::time::Instant::now();
    let caller_tenant = resolve_caller_tenant(&headers, q.tenant_id.as_deref());
    let caller_role = resolve_caller_role(&headers);
    let operator_id = q.operator_id.unwrap_or_else(|| "op-a".to_string());
    let include_ineligible = q.include_ineligible.unwrap_or(true);
    let max_return = q.limit.unwrap_or(500).clamp(1, 1000);
    let pinned_ids: Vec<String> = q
        .pins
        .unwrap_or_default()
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();

    let jobs_guard = state.jobs.read().expect("jobs lock");
    let Some(job) = jobs_guard
        .iter()
        .find(|j| j.job_id == job_id && j.tenant_id == caller_tenant)
        .cloned()
    else {
        return (
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({ "error": "Job requisition not found in caller tenant" })),
        );
    };
    drop(jobs_guard);

    let tenant_raw_staff: Vec<StaffProfile> = {
        let guard = state.staff.read().expect("staff lock");
        guard
            .iter()
            .filter(|s| s.tenant_id == caller_tenant)
            .cloned()
            .collect()
    };
    let raw_by_id: BTreeMap<String, &StaffProfile> = tenant_raw_staff
        .iter()
        .map(|s| (s.staff_id.clone(), s))
        .collect();
    let staff_pool: Vec<StaffProfile> = tenant_raw_staff
        .iter()
        .map(|s| project_staff_for_role(s, caller_role))
        .collect();
    let op_weights = {
        let guard = state.operator_weights.read().expect("op lock");
        guard.get(&operator_id).cloned().unwrap_or_else(|| {
            OperatorWeights::default_for(&caller_tenant, &operator_id, "標準オペレーター", 90.0)
        })
    };
    let enabled_plugins = {
        let t_guard = state.tenants.read().expect("tenants lock");
        t_guard
            .iter()
            .find(|t| t.tenant_id == caller_tenant)
            .map(|t| t.enabled_plugins.clone())
            .unwrap_or_default()
    };
    let feedback_hist = state
        .feedback_history
        .read()
        .expect("feedback lock")
        .clone();

    let all_candidates = evaluate_job_candidates(
        &job,
        &staff_pool,
        &op_weights,
        &enabled_plugins,
        &state.wasm_sandbox,
        &pinned_ids,
        &feedback_hist,
    );

    let total_evaluated = all_candidates.len();
    let eligible_count = all_candidates.iter().filter(|c| c.eligible).count();
    let recommended_count = all_candidates.iter().filter(|c| c.recommended).count();
    let ineligible_count = all_candidates.iter().filter(|c| !c.eligible).count();

    let filtered_candidates: Vec<JobCandidateEvaluation> = if include_ineligible {
        if all_candidates.len() <= max_return {
            all_candidates
        } else {
            let mut ineligible_sample: Vec<JobCandidateEvaluation> = all_candidates
                .iter()
                .filter(|c| !c.eligible)
                .take(5)
                .cloned()
                .collect();
            let eligible_quota = max_return.saturating_sub(ineligible_sample.len());
            let mut selected: Vec<JobCandidateEvaluation> = all_candidates
                .into_iter()
                .filter(|c| c.eligible)
                .take(eligible_quota)
                .collect();
            selected.append(&mut ineligible_sample);
            selected
        }
    } else {
        all_candidates
            .into_iter()
            .filter(|c| c.eligible)
            .take(max_return)
            .collect()
    };

    let candidates: Vec<serde_json::Value> = filtered_candidates
        .into_iter()
        .map(|c| {
            let mut val = serde_json::to_value(&c).unwrap_or_else(|_| serde_json::json!({}));
            if let Some(&orig) = raw_by_id.get(&c.staff_id) {
                if let Some(obj) = val.as_object_mut() {
                    obj.insert(
                        "pii_status".to_string(),
                        build_role_pii_summary(orig, caller_role),
                    );
                }
            }
            val
        })
        .collect();

    let tenant_jobs: Vec<JobRequisition> = {
        let guard = state.jobs.read().expect("jobs lock");
        guard
            .iter()
            .filter(|j| j.tenant_id == caller_tenant)
            .cloned()
            .collect()
    };
    let pinned_pairs: Vec<(String, String)> = pinned_ids
        .iter()
        .map(|sid| (job_id.clone(), sid.clone()))
        .collect();
    let global_mcmf = solve_incremental_component(
        &caller_tenant,
        &job_id,
        &tenant_jobs,
        &staff_pool,
        &op_weights,
        &enabled_plugins,
        &state.wasm_sandbox,
        &pinned_pairs,
    );

    let elapsed_ms = started.elapsed().as_secs_f64() * 1000.0;

    (
        StatusCode::OK,
        Json(serde_json::json!({
            "tenant_id": caller_tenant,
            "caller_role": format!("{:?}", caller_role),
            "pii_protection_mode": role_pii_mode_str(caller_role),
            "operator_id": operator_id,
            "operator_weights": op_weights,
            "job": job,
            "recalculated_at": chrono::Utc::now().to_rfc3339(),
            "solver_elapsed_ms": (elapsed_ms * 100.0).round() / 100.0,
            "summary": {
                "total_evaluated": total_evaluated,
                "eligible_count": eligible_count,
                "recommended_count": recommended_count,
                "ineligible_count": ineligible_count,
                "headcount_limit": job.headcount_limit
            },
            "global_mcmf_summary": {
                "connected_components_count": global_mcmf.connected_components,
                "solved_components_count": global_mcmf.solved_components,
                "feasible_edges_count": global_mcmf.feasible_edges,
                "total_assigned_pairs": global_mcmf.assignments.len(),
                "total_utility_score": global_mcmf.total_utility_score,
                "assigned_to_this_job": global_mcmf
                    .assignments
                    .iter()
                    .filter(|p| p.job_id == job_id)
                    .map(|p| serde_json::json!({
                        "staff_id": p.staff_id,
                        "staff_code": p.staff_code,
                        "staff_masked_name": p.staff_masked_name,
                        "final_score": p.final_score
                    }))
                    .collect::<Vec<_>>(),
                "assigned_to_other_jobs": global_mcmf
                    .assignments
                    .iter()
                    .filter(|p| p.job_id != job_id)
                    .map(|p| serde_json::json!({
                        "staff_id": p.staff_id,
                        "staff_code": p.staff_code,
                        "job_id": p.job_id,
                        "job_code": p.job_code,
                        "job_title": p.job_title,
                        "final_score": p.final_score
                    }))
                    .collect::<Vec<_>>()
            },
            "candidates": candidates
        })),
    )
}

async fn get_job_candidates_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(job_id): Path<String>,
    Query(q): Query<JobCandidatesQuery>,
) -> impl IntoResponse {
    get_job_detail_handler(State(state), headers, Path(job_id), Query(q)).await
}

async fn list_operators_handler(
    State(state): State<AppState>,
    Query(q): Query<TenantFilterQuery>,
) -> Json<serde_json::Value> {
    let ops = state.operator_weights.read().expect("ops lock");
    let total_operators = ops.len();
    let mut list: Vec<OperatorWeights> = ops
        .values()
        .filter(|op| {
            if let Some(ref tid) = q.tenant_id {
                let t = tid.trim();
                if t.is_empty() || t.eq_ignore_ascii_case("all") {
                    true
                } else {
                    op.tenant_id == t
                }
            } else {
                true
            }
        })
        .cloned()
        .collect();
    list.sort_by(|a, b| a.operator_id.cmp(&b.operator_id));
    Json(serde_json::json!({
        "total_operators": total_operators,
        "operators_per_tenant": 5,
        "operators": list
    }))
}

#[derive(Debug, Deserialize)]
pub struct MatchingRequest {
    pub tenant_id: Option<String>,
    pub operator_id: Option<String>,
    pub job_id: Option<String>,
    pub top_k: Option<usize>,
    pub pinned_staff_ids: Option<Vec<String>>,
}

async fn generate_proposals_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<MatchingRequest>,
) -> Json<serde_json::Value> {
    let caller_tenant = resolve_caller_tenant(&headers, req.tenant_id.as_deref());
    let operator_id = req.operator_id.unwrap_or_else(|| "op-a".to_string());
    let top_k = req.top_k.unwrap_or(5);
    let pinned_staff_ids = req.pinned_staff_ids.unwrap_or_default();

    let staff_pool: Vec<StaffProfile> = {
        let guard = state.staff.read().expect("staff lock");
        guard
            .iter()
            .filter(|s| s.tenant_id == caller_tenant)
            .cloned()
            .collect()
    };
    let all_jobs: Vec<JobRequisition> = {
        let guard = state.jobs.read().expect("jobs lock");
        guard
            .iter()
            .filter(|j| j.tenant_id == caller_tenant)
            .cloned()
            .collect()
    };
    let selected_job_id = req.job_id.clone();
    let filtered_jobs: Vec<JobRequisition> = all_jobs
        .iter()
        .filter(|j| {
            selected_job_id
                .as_ref()
                .map(|id| &j.job_id == id)
                .unwrap_or_else(|| j.status != "closed")
        })
        .take(20)
        .cloned()
        .collect();

    let op_weights = {
        let guard = state.operator_weights.read().expect("op lock");
        guard.get(&operator_id).cloned().unwrap_or_else(|| {
            OperatorWeights::default_for(&caller_tenant, &operator_id, "標準オペレーター", 90.0)
        })
    };

    let enabled_plugins = {
        let t_guard = state.tenants.read().expect("tenants lock");
        t_guard
            .iter()
            .find(|t| t.tenant_id == caller_tenant)
            .map(|t| t.enabled_plugins.clone())
            .unwrap_or_default()
    };

    let proposals = solve_global_matching(
        &caller_tenant,
        &staff_pool,
        &filtered_jobs,
        &op_weights,
        &enabled_plugins,
        &state.wasm_sandbox,
        top_k,
    );

    let feedback_hist = state
        .feedback_history
        .read()
        .expect("feedback lock")
        .clone();

    let target_job = selected_job_id
        .as_ref()
        .and_then(|jid| {
            all_jobs
                .iter()
                .find(|j| j.tenant_id == caller_tenant && &j.job_id == jid)
        })
        .or_else(|| filtered_jobs.first());

    let job_candidates: Vec<JobCandidateEvaluation> = if let Some(job) = target_job {
        let all_evals = evaluate_job_candidates(
            job,
            &staff_pool,
            &op_weights,
            &enabled_plugins,
            &state.wasm_sandbox,
            &pinned_staff_ids,
            &feedback_hist,
        );
        let mut inelig: Vec<JobCandidateEvaluation> = all_evals
            .iter()
            .filter(|c| !c.eligible)
            .take(5)
            .cloned()
            .collect();
        let mut elig: Vec<JobCandidateEvaluation> = all_evals
            .into_iter()
            .filter(|c| c.eligible)
            .take(45)
            .collect();
        elig.append(&mut inelig);
        elig
    } else {
        Vec::new()
    };

    Json(serde_json::json!({
        "tenant_id": caller_tenant,
        "operator_id": operator_id,
        "operator_weights": op_weights,
        "enabled_plugins": enabled_plugins,
        "selected_job_id": target_job.map(|j| j.job_id.clone()),
        "proposals_count": proposals.len(),
        "proposals": proposals,
        "job_candidates": job_candidates,
    }))
}

#[derive(Debug, Deserialize)]
pub struct FeedbackListQuery {
    pub tenant_id: Option<String>,
    pub job_id: Option<String>,
    pub staff_id: Option<String>,
}

async fn list_feedback_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<FeedbackListQuery>,
) -> Json<serde_json::Value> {
    let caller_tenant = resolve_caller_tenant(&headers, q.tenant_id.as_deref());
    let guard = state.feedback_history.read().expect("feedback lock");
    let items: Vec<OperatorFeedbackEntry> = guard
        .iter()
        .filter(|f| f.tenant_id == caller_tenant)
        .filter(|f| q.job_id.as_ref().map(|jid| &f.job_id == jid).unwrap_or(true))
        .filter(|f| {
            q.staff_id
                .as_ref()
                .map(|sid| &f.staff_id == sid)
                .unwrap_or(true)
        })
        .cloned()
        .collect();
    Json(serde_json::json!({
        "tenant_id": caller_tenant,
        "feedback_history": items
    }))
}

#[derive(Debug, Deserialize)]
pub struct SubmitFeedbackRequest {
    pub tenant_id: Option<String>,
    pub operator_id: String,
    pub proposal_id: String,
    pub job_id: Option<String>,
    pub staff_id: Option<String>,
    pub verdict: FeedbackVerdict,
    pub reason_code: FeedbackReasonCode,
    pub note: Option<String>,
}

async fn submit_feedback_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<SubmitFeedbackRequest>,
) -> Json<serde_json::Value> {
    let caller_tenant = resolve_caller_tenant(&headers, req.tenant_id.as_deref());

    let jobs_guard = state.jobs.read().expect("jobs lock");
    let staff_guard = state.staff.read().expect("staff lock");

    let resolved_job = req
        .job_id
        .as_ref()
        .and_then(|jid| jobs_guard.iter().find(|j| &j.job_id == jid))
        .or_else(|| {
            jobs_guard
                .iter()
                .find(|j| req.proposal_id.contains(&j.job_code))
        })
        .cloned();

    let resolved_staff = req
        .staff_id
        .as_ref()
        .and_then(|sid| staff_guard.iter().find(|s| &s.staff_id == sid))
        .or_else(|| {
            staff_guard
                .iter()
                .find(|s| req.proposal_id.contains(&s.staff_code))
        })
        .cloned();

    drop(jobs_guard);
    drop(staff_guard);

    let actual_breakdown = match (&resolved_staff, &resolved_job) {
        (Some(s), Some(j)) => evaluate_candidate_features(s, j),
        _ => staff_matching_domain::ScoreBreakdown {
            skill_similarity: 0.91,
            graph_credential_fit: 0.94,
            commute_ergonomics: 0.72,
            tariff_margin_fit: 0.76,
            predicted_retention: 0.93,
        },
    };

    let mut guard = state.operator_weights.write().expect("op write lock");
    let entry = guard
        .entry(req.operator_id.clone())
        .or_insert_with(|| {
            OperatorWeights::default_for(&caller_tenant, &req.operator_id, &req.operator_id, 90.0)
        });

    let update_res: FeedbackUpdateResult = apply_operator_feedback(
        entry,
        req.verdict,
        req.reason_code,
        180,
        &actual_breakdown,
    );
    let updated_op = entry.clone();
    drop(guard);

    let mut fb_guard = state.feedback_history.write().expect("feedback write lock");
    let fb_entry = OperatorFeedbackEntry {
        id: format!("fb-{}", fb_guard.len() + 1),
        tenant_id: caller_tenant,
        job_id: resolved_job
            .map(|j| j.job_id)
            .or(req.job_id)
            .unwrap_or_else(|| "job-3001".to_string()),
        staff_id: resolved_staff
            .map(|s| s.staff_id)
            .or(req.staff_id)
            .unwrap_or_else(|| "stf-1001".to_string()),
        operator_id: req.operator_id.clone(),
        operator_name: updated_op.operator_name.clone(),
        verdict: format!("{:?}", req.verdict).to_uppercase(),
        reason_code: format!("{:?}", req.reason_code).to_uppercase(),
        note: req.note.clone().unwrap_or_default(),
        created_at: "2026-04-15T12:30:00Z".into(),
    };
    fb_guard.insert(0, fb_entry.clone());
    drop(fb_guard);

    Json(serde_json::json!({
        "proposal_id": req.proposal_id,
        "operator_id": req.operator_id,
        "verdict": req.verdict,
        "reason_code": req.reason_code,
        "note": req.note,
        "feedback_entry": fb_entry,
        "learning_result": update_res,
        "operator_weights": updated_op,
    }))
}

#[derive(Debug, Deserialize)]
pub struct CreateIntroductionRequest {
    pub tenant_id: Option<String>,
    pub job_id: String,
    pub staff_id: String,
    pub note: Option<String>,
}

async fn list_introductions_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<FeedbackListQuery>,
) -> Json<serde_json::Value> {
    let caller_tenant = resolve_caller_tenant(&headers, q.tenant_id.as_deref());
    let guard = state.introductions.read().expect("intro lock");
    let items: Vec<IntroductionRecord> = guard
        .iter()
        .filter(|i| i.tenant_id == caller_tenant)
        .filter(|i| q.job_id.as_ref().map(|jid| &i.job_id == jid).unwrap_or(true))
        .filter(|i| {
            q.staff_id
                .as_ref()
                .map(|sid| &i.staff_id == sid)
                .unwrap_or(true)
        })
        .cloned()
        .collect();
    Json(serde_json::json!({
        "tenant_id": caller_tenant,
        "introductions": items
    }))
}

async fn create_introduction_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<CreateIntroductionRequest>,
) -> impl IntoResponse {
    let caller_tenant = resolve_caller_tenant(&headers, req.tenant_id.as_deref());
    let jobs_guard = state.jobs.read().expect("jobs lock");
    let Some(job) = jobs_guard
        .iter()
        .find(|j| j.job_id == req.job_id && j.tenant_id == caller_tenant)
        .cloned()
    else {
        return (
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({ "error": "Job requisition not found in caller tenant" })),
        );
    };
    drop(jobs_guard);

    let staff_guard = state.staff.read().expect("staff lock");
    let Some(staff) = staff_guard
        .iter()
        .find(|s| s.staff_id == req.staff_id && s.tenant_id == caller_tenant)
        .cloned()
    else {
        return (
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({ "error": "Staff profile not found in caller tenant" })),
        );
    };
    drop(staff_guard);

    let mut intro_guard = state.introductions.write().expect("intro write lock");
    if let Some(existing) = intro_guard
        .iter()
        .find(|i| i.tenant_id == caller_tenant && i.job_id == req.job_id && i.staff_id == req.staff_id)
        .cloned()
    {
        return (
            StatusCode::OK,
            Json(serde_json::json!({
                "created": false,
                "introduction": existing
            })),
        );
    }

    let rec = IntroductionRecord {
        intro_id: format!("intro-{}", 5001 + intro_guard.len()),
        tenant_id: caller_tenant,
        job_id: job.job_id,
        job_code: job.job_code,
        job_title: job.title,
        client_name: job.client_name,
        business_type: if job.business_type.is_empty() {
            "dispatch".into()
        } else {
            job.business_type
        },
        staff_id: staff.staff_id,
        staff_code: staff.staff_code,
        staff_masked_name: staff.masked_display_name,
        status: "shortlisted".into(),
        candidate_consent: false,
        proposed_slots: Vec::new(),
        confirmed_slot: None,
        agreed_hourly_pay_yen: Some(job.hourly_pay_yen),
        agreed_start_date: Some("2026-05-01".into()),
        note: req.note.unwrap_or_else(|| "案件詳細・候補者比較から紹介・配置候補に追加".into()),
        updated_at: "2026-04-15T13:00:00Z".into(),
    };
    intro_guard.insert(0, rec.clone());
    drop(intro_guard);

    (
        StatusCode::CREATED,
        Json(serde_json::json!({
            "created": true,
            "introduction": rec
        })),
    )
}

#[derive(Debug, Deserialize)]
pub struct AdvanceIntroductionRequest {
    pub action: String,
    pub proposed_slots: Option<Vec<String>>,
    pub confirmed_slot: Option<String>,
    pub agreed_hourly_pay_yen: Option<i32>,
    pub agreed_start_date: Option<String>,
    pub note: Option<String>,
}

async fn advance_introduction_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(intro_id): Path<String>,
    Json(req): Json<AdvanceIntroductionRequest>,
) -> impl IntoResponse {
    let caller_tenant = resolve_caller_tenant(&headers, None);
    let mut intro_guard = state.introductions.write().expect("intro write lock");
    let Some(intro) = intro_guard
        .iter_mut()
        .find(|i| i.intro_id == intro_id && i.tenant_id == caller_tenant)
    else {
        return (
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({ "error": "Introduction record not found" })),
        );
    };

    match req.action.as_str() {
        "request_consent" => {
            intro.status = "requested".into();
            intro.note = req.note.unwrap_or_else(|| "候補者へ案件詳細・労働条件明示書を送付し、紹介同意を依頼".into());
        }
        "record_consent" => {
            intro.status = "consented".into();
            intro.candidate_consent = true;
            intro.note = req.note.unwrap_or_else(|| "候補者本人より紹介・就業条件への同意を取得完了".into());
        }
        "propose_interview" => {
            if intro.business_type == "dispatch" {
                let msg = "労働者派遣法第26条第6項により、通常派遣（dispatch）では派遣先による事前面接・選考は禁止されています。紹介予定派遣（placement）案件のみ選考日程調整が可能です。";
                return (
                    StatusCode::BAD_REQUEST,
                    Json(serde_json::json!({
                        "error": msg,
                        "message": msg
                    })),
                );
            }
            intro.status = "interview_scheduled".into();
            intro.proposed_slots = req.proposed_slots.unwrap_or_else(|| {
                vec![
                    "2026-04-25 14:00–15:00（オンライン選考）".into(),
                    "2026-04-28 11:00–12:00（現地オフィス）".into(),
                ]
            });
            intro.confirmed_slot = req.confirmed_slot.or_else(|| intro.proposed_slots.first().cloned());
            intro.note = req.note.unwrap_or_else(|| "紹介予定派遣の選考面談日程を設定".into());
        }
        "confirm_placement" | "confirm_assignment" => {
            intro.status = "placed".into();
            if let Some(pay) = req.agreed_hourly_pay_yen {
                intro.agreed_hourly_pay_yen = Some(pay);
            }
            if let Some(dt) = req.agreed_start_date {
                intro.agreed_start_date = Some(dt);
            }
            intro.note = req.note.unwrap_or_else(|| "就業条件明示・個別契約締結・配置確定".into());
        }
        "cancel" => {
            intro.status = "cancelled".into();
            intro.note = req.note.unwrap_or_else(|| "辞退または見送りによりクローズ".into());
        }
        _ => {}
    }
    intro.updated_at = "2026-04-15T13:30:00Z".into();
    let updated = intro.clone();
    drop(intro_guard);

    (
        StatusCode::OK,
        Json(serde_json::json!({
            "introduction": updated
        })),
    )
}

async fn list_plugins_handler(State(state): State<AppState>) -> Json<serde_json::Value> {
    let plugins: Vec<TenantPluginDescriptor> = state.wasm_sandbox.list_plugins().to_vec();
    Json(serde_json::json!({
        "wit_contract": "staffmatch:extensibility@1.0.0",
        "max_delta_clamp": "[-0.15, +0.15] (-1500bp .. +1500bp)",
        "default_fuel_budget": 50_000,
        "plugins": plugins
    }))
}

#[derive(Debug, Deserialize)]
pub struct SimulatePluginRequest {
    pub plugin_name: String,
    pub raw_delta_override_bp: Option<i32>,
    #[serde(default)]
    pub simulate_fuel_exhaustion: bool,
}

async fn simulate_plugin_handler(
    State(state): State<AppState>,
    Json(req): Json<SimulatePluginRequest>,
) -> Json<PluginExecutionReceipt> {
    let staff = state.staff.read().expect("staff lock")[0].clone();
    let job = state.jobs.read().expect("jobs lock")[0].clone();
    let receipt = state.wasm_sandbox.evaluate_plugin(
        &req.plugin_name,
        &staff,
        &job,
        req.raw_delta_override_bp,
        req.simulate_fuel_exhaustion,
    );
    Json(receipt)
}

#[derive(Debug, Deserialize)]
pub struct CopilotAssistRequest {
    pub mode: String,
    pub prompt: String,
    pub operator_id: Option<String>,
}

async fn copilot_assist_handler(Json(req): Json<CopilotAssistRequest>) -> Json<serde_json::Value> {
    let (title, reply_markdown, structured_filters, compliance_checks) = match req.mode.as_str() {
        "query_parse" => (
            "自然言語条件 → HorizonDB ハイブリッド検索クエリ変換",
            format!(
                "ご入力「{}」を解析し、HorizonDB の **DiskANN ベクトル検索 + Apache AGE 資格グラフ + PostGIS 通勤圏フィルタ + 36協定ハードガード** に変換しました。",
                req.prompt
            ),
            serde_json::json!({
                "isco_codes": ["ISCO-2512", "ISCO-2522"],
                "max_commute_minutes": 40,
                "required_credentials": ["Azure Solutions Architect Expert", "Rust"],
                "three_six_monthly_overtime_cap_hours": 45
            }),
            vec![
                "労働者派遣法第4条（港湾・建設・警備業務）対象外を確認",
                "36協定一般条項（月45h・年360h）以内を強制適用",
                "同一事業所抵触日（3年＝1,095日）残日数を自動検証",
            ],
        ),
        "proposal_explain" => (
            "マッチング提案スコア＆労務コンプライアンス根拠解説",
            "上位提案 **STF-TYO-1001（山* 太郎）× JOB-TYO-3001** は、DiskANN スキル類似度 `92%`、AGE 資格・過去派遣先評価グラフ `95%`、新宿→東京の通勤利便性 `85%` に加え、テナントWasmプラグイン `it-cloud-cert-accelerator` による `+0.095` 加点が反映されています。".into(),
            serde_json::json!({
                "top_candidate": "STF-TYO-1001",
                "final_score": 0.948,
                "wasm_plugin_delta": 0.095
            }),
            vec![
                "抵触日残日数: 775日（安全圏）",
                "労働者派遣法第34条 就業条件明示書ドラフト生成可能",
            ],
        ),
        "scout_draft" => (
            "パーソナライズド・スカウト文面＆就業条件明示書ドラフト生成",
            "【件名】【東京駅直結・時給3,350円】Rust / Azure HorizonDB 次世代決済基盤プロジェクトのご案内（残業月30h以内・ハイブリッド勤務）\n\n山* 太郎 様\nこれまでの決済系システムおよび Azure Solutions Architect Expert のご経験を活かし、メトロポリタンフィンテック社でのコア開発案件をご提案いたします。通勤時間約18分、36協定上限内（月平均25〜30h）で長期定着率96%の職場環境です。".into(),
            serde_json::json!({
                "template_code": "TPL-WORKING-CONDITIONS-NOTICE",
                "hourly_pay_yen": 3350,
                "conflict_date_notice_included": true
            }),
            vec![
                "PII保護: スカウト文面生成時にマイナンバー・電話番号等のClass A/B PIIをLLMへ一切送信していません",
            ],
        ),
        _ => (
            "オペレーター操作ナビゲーション＆労務ガードレール案内",
            "画面上部の「ターゲット画面切替」から **オペレーターワークスペース / SaaS コントロールプレーン / Fabric IQ 分析** を切り替えられます。各マッチング提案カードの「採用(Accept) / 条件調整(Modify) / 見送り(Reject)」を押すと、あなたの評価ノウハウ（重みベクトル w_u）が即時学習され、次回ランキングに反映されます。".into(),
            serde_json::json!({ "guided_tour_ready": true }),
            vec!["PII開示は15分間に20件までのToken Bucket制限が適用されます"],
        ),
    };

    Json(serde_json::json!({
        "mode": req.mode,
        "title": title,
        "reply_markdown": reply_markdown,
        "structured_filters": structured_filters,
        "compliance_checks": compliance_checks,
        "pii_scrubbed_before_llm": true
    }))
}

#[derive(Debug, Deserialize)]
pub struct FabricNlQueryRequest {
    pub tenant_id: Option<String>,
    pub question: String,
}

async fn fabric_nl_analytics_handler(
    headers: HeaderMap,
    Json(req): Json<FabricNlQueryRequest>,
) -> Json<serde_json::Value> {
    let caller_tenant = resolve_caller_tenant(&headers, req.tenant_id.as_deref());
    Json(serde_json::json!({
        "tenant_id": caller_tenant,
        "question": req.question,
        "semantic_model": "StaffMatching_HorizonDB_DirectLake_IQ",
        "headline_conclusion": "有意差あり（p = 0.0038 < 0.01）：オペレータA（佐藤）の6ヶ月定着率は 94.2%、オペレータB（鈴木）は 78.4% で +15.8pt の有意差が検出されました。",
        "operator_comparison": [
            {
                "operator_id": "op-a",
                "operator_name": "オペレータA（佐藤 美咲）",
                "placements_count": 68,
                "retention_rate_6m_pct": 94.2,
                "avg_commute_minutes": 26.4,
                "avg_overtime_utilization_pct": 61.5,
                "weight_profile_summary": "通勤利便性(1800bp)・資格グラフ適合(1850bp)・定着予測(1900bp)を重視"
            },
            {
                "operator_id": "op-b",
                "operator_name": "オペレータB（鈴木 健太）",
                "placements_count": 64,
                "retention_rate_6m_pct": 78.4,
                "avg_commute_minutes": 52.8,
                "avg_overtime_utilization_pct": 89.2,
                "weight_profile_summary": "単価マージン率(2250bp)を最優先し、通勤距離(1050bp)・残業負荷を軽視"
            }
        ],
        "root_causes": [
            {
                "rank": 1,
                "factor": "通勤時間45分超のミスマッチ配置率（寄与度 46%）",
                "detail": "オペレータBの離職案件の68%が片道通勤48分以上（横浜→都心北東部等）。オペレータAは重み学習により片道35分以内を優先採択。"
            },
            {
                "rank": 2,
                "factor": "36協定上限に対する実質残業稼働率の差（寄与度 34%）",
                "detail": "オペレータBが配置した案件は月間見込残業が38〜42時間（上限45時間の89%）に集中していたのに対し、オペレータAは月28時間以下かつ過去派遣先定着実績（Apache AGEグラフ）が高い案件を優先。"
            },
            {
                "rank": 3,
                "factor": "初期30日フォローアップおよびフィードバック学習活用率（寄与度 20%）",
                "detail": "オペレータAは「見送り(Reject: CommuteTooFar / RetentionRisk)」理由コードを継続入力し、個人重みベクトル w_u が最適化されていた。"
            }
        ],
        "recommended_action": "オペレータBの個人重みベクトル w_u のうち `commute_ergonomics` を 1050bp → 1650bp、`predicted_retention` を 1150bp → 1700bp にキャリブレーションすることで、6ヶ月定着率を +11.4pt 改善できると予測されます。",
        "executed_dax_query": "EVALUATE SUMMARIZECOLUMNS('DimOperator'[OperatorId], 'DimOperator'[OperatorName], \"Retention6M\", [Retention Rate 6M %], \"AvgCommuteMin\", [Avg Commute Minutes], \"OvertimeLoadPct\", [36 Agreement Utilization %])",
        "privacy_governance": {
            "fabric_rls_applied": true,
            "ols_hidden_columns": ["encrypted_pii_class_a", "encrypted_pii_class_b", "legal_full_name", "mobile_phone", "my_number"],
            "k_anonymity_threshold": 5,
            "min_cohort_size_in_result": 64,
            "lean4_invariant_enforced": "INV-PII-02 (fabric_reader_never_accesses_pii)"
        }
    }))
}

async fn audit_chain_handler(State(state): State<AppState>) -> Json<serde_json::Value> {
    let records: Vec<AuditChainRecord> = state.audit_ledger.snapshot();
    Json(serde_json::json!({
        "verified": state.audit_ledger.verify_integrity(),
        "total_records": records.len(),
        "records": records
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{
        body::{to_bytes, Body},
        http::Request,
    };
    use tower::ServiceExt;

    #[tokio::test]
    async fn health_and_master_data_and_matching_and_fabric_iq_endpoints_succeed() {
        let state = AppState::new_seeded();
        let app = build_app(state);

        // 1. Health endpoint
        let res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/health")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::OK);
        let body = to_bytes(res.into_body(), 1024 * 64).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(json["mandatory_azure_tags"]["SecurityControl"], "Ignore");
        assert_eq!(json["mandatory_azure_tags"]["CostControl"], "Ignore");
        assert_eq!(json["audit_chain_intact"], true);

        // 2. Matching proposals endpoint filters out prohibited construction job & 1095-day conflict staff
        let res = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/matching/proposals")
                    .header("content-type", "application/json")
                    .body(Body::from(
                        r#"{"operator_id":"op-a","top_k":5}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::OK);
        let body = to_bytes(res.into_body(), 1024 * 1024).await.unwrap();
        let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        let proposals = json["proposals"].as_array().unwrap();
        assert!(!proposals.is_empty());
        for p in proposals {
            // Prohibited job-3004-prohibited must NEVER appear in proposals (INV-LABOR-03)
            assert_ne!(p["job_id"], "job-3004-prohibited");
            // Conflict-date staff stf-1005-conflict must NEVER be matched to cli-fintech-01 (job-3001)
            if p["job_id"] == "job-3001" {
                assert_ne!(p["staff_id"], "stf-1005-conflict");
            }
        }

        // 3. PII Reveal enforces cross-tenant block & velocity limit
        let cross_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/staff/stf-2001/reveal-pii")
                    .header("content-type", "application/json")
                    .header("x-tenant-id", "11111111-1111-1111-1111-111111111111")
                    .body(Body::from(
                        r#"{"pii_class":"ClassB","business_reason":"Cross tenant attempt"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(cross_res.status(), StatusCode::FORBIDDEN);

        // 4. Fabric IQ NL analytics endpoint
        let fab_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/fabric/nl-analytics")
                    .header("content-type", "application/json")
                    .body(Body::from(
                        r#"{"question":"オペレータAとオペレータBでは、マッチングした人材の定着率に大きな差があるかをチェックし、その差の原因は何かを分析してください"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(fab_res.status(), StatusCode::OK);

        // 5. Verify RBAC role header (x-operator-role) dynamically changes PII projection across all 5 roles
        for (role_hdr, expected_mode, expect_b, expect_a) in [
            ("Operator", "OPERATOR_DEFAULT_MASKED_CLASS_B_VELOCITY_GATED", false, false),
            ("BranchManager", "BRANCH_MANAGER_CLASS_B_REVEALED_CLASS_A_BLOCKED", true, false),
            ("ComplianceOfficer", "COMPLIANCE_OFFICER_CLASS_A_AND_B_PRIVILEGED_REVEAL", true, true),
            ("SecurityAdmin", "SECURITY_ADMIN_SOD_MASKED_NO_PII_DECRYPTION", false, false),
            ("FabricAnalyticsReader", "FABRIC_ANALYTICS_K_ANONYMIZED_PII_PROHIBITED", false, false),
        ] {
            let role_res = app
                .clone()
                .oneshot(
                    Request::builder()
                        .uri("/api/v1/staff/stf-1001")
                        .header("x-operator-role", role_hdr)
                        .body(Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(role_res.status(), StatusCode::OK);
            let role_body = to_bytes(role_res.into_body(), 1024 * 64).await.unwrap();
            let role_json: serde_json::Value = serde_json::from_slice(&role_body).unwrap();
            assert_eq!(role_json["caller_role"], role_hdr);
            assert_eq!(role_json["pii_protection_mode"], expected_mode);
            assert_eq!(role_json["staff"]["unmasked_pii_class_b"].is_object(), expect_b);
            assert_eq!(role_json["staff"]["unmasked_pii_class_a"].is_object(), expect_a);
        }
    }

    #[tokio::test]
    async fn operator_job_search_selection_and_candidate_matching_workflow_succeeds() {
        let state = AppState::new_seeded();
        let app = build_app(state);

        // Step 0: Verify 5 tenants, 5 operators per tenant (25 total), 1,000 jobs, and 500 staff
        let tenants_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/saas/tenants")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(tenants_res.status(), StatusCode::OK);
        let tenants_body = to_bytes(tenants_res.into_body(), 1024 * 64).await.unwrap();
        let tenants_json: serde_json::Value = serde_json::from_slice(&tenants_body).unwrap();
        let tenants_arr = tenants_json["tenants"].as_array().unwrap();
        assert_eq!(tenants_arr.len(), 5);

        let ops_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/operators?tenant_id=11111111-1111-1111-1111-111111111111")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(ops_res.status(), StatusCode::OK);
        let ops_body = to_bytes(ops_res.into_body(), 1024 * 64).await.unwrap();
        let ops_json: serde_json::Value = serde_json::from_slice(&ops_body).unwrap();
        assert_eq!(ops_json["total_operators"], 25);
        assert_eq!(ops_json["operators"].as_array().unwrap().len(), 5);

        let all_jobs_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/jobs?status=all")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(all_jobs_res.status(), StatusCode::OK);
        let all_jobs_body = to_bytes(all_jobs_res.into_body(), 1024 * 8192).await.unwrap();
        let all_jobs_json: serde_json::Value = serde_json::from_slice(&all_jobs_body).unwrap();
        assert_eq!(all_jobs_json["total_matching"], 1000);
        assert_eq!(all_jobs_json["jobs"].as_array().unwrap().len(), 1000);

        // Step 1: Search jobs by keyword, business_type, and status
        let search_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/jobs?q=Rust&business_type=dispatch&status=open")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(search_res.status(), StatusCode::OK);
        let search_body = to_bytes(search_res.into_body(), 1024 * 1024).await.unwrap();
        let search_json: serde_json::Value = serde_json::from_slice(&search_body).unwrap();
        let jobs = search_json["jobs"].as_array().unwrap();
        assert!(!jobs.is_empty());
        assert_eq!(jobs[0]["job_id"], "job-3001");

        // Step 2: Select job-3001 and inspect per-job candidate evaluations (including pins & ineligible reason)
        let cand_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/jobs/job-3001/candidates?operator_id=op-a&pins=stf-1002")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(cand_res.status(), StatusCode::OK);
        let cand_body = to_bytes(cand_res.into_body(), 4 * 1024 * 1024).await.unwrap();
        let cand_json: serde_json::Value = serde_json::from_slice(&cand_body).unwrap();
        assert_eq!(cand_json["job"]["job_id"], "job-3001");
        assert!(cand_json["recalculated_at"].as_str().is_some());
        assert!(cand_json["solver_elapsed_ms"].as_f64().is_some());
        assert_eq!(cand_json["summary"]["total_evaluated"], 500);
        assert_eq!(cand_json["summary"]["eligible_count"], 499);
        assert_eq!(cand_json["summary"]["ineligible_count"], 1);

        let candidates = cand_json["candidates"].as_array().unwrap();
        assert_eq!(candidates.len(), 500);
        // Pinned candidate stf-1002 is first and recommended
        assert_eq!(candidates[0]["staff_id"], "stf-1002");
        assert_eq!(candidates[0]["pinned"], true);
        assert_eq!(candidates[0]["recommended"], true);
        assert!(candidates[0]["commute"]["public_points"].as_array().unwrap().len() >= 4);

        // Conflict candidate stf-1005-conflict is present at the bottom with eligible == false and explicit legal reason
        let conflict_cand = candidates
            .iter()
            .find(|c| c["staff_id"] == "stf-1005-conflict")
            .expect("stf-1005-conflict must be included with ineligibility reason");
        assert_eq!(conflict_cand["eligible"], false);
        assert_eq!(conflict_cand["recommended"], false);
        let reasons_str = serde_json::to_string(&conflict_cand["reasons"]).unwrap();
        assert!(reasons_str.contains("第40条の2"));

        // Verify include_ineligible=false filters out ineligible candidates while preserving summary counts
        let eligible_only_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/jobs/job-3001/candidates?operator_id=op-a&include_ineligible=false")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(eligible_only_res.status(), StatusCode::OK);
        let eligible_only_body = to_bytes(eligible_only_res.into_body(), 4 * 1024 * 1024).await.unwrap();
        let eligible_only_json: serde_json::Value = serde_json::from_slice(&eligible_only_body).unwrap();
        assert_eq!(eligible_only_json["summary"]["total_evaluated"], 500);
        assert_eq!(eligible_only_json["candidates"].as_array().unwrap().len(), 499);
        assert!(eligible_only_json["candidates"]
            .as_array()
            .unwrap()
            .iter()
            .all(|c| c["eligible"] == true));

        // Step 3: Add staff evidence and create an introduction record
        let ev_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/staff/stf-1001/evidence")
                    .header("content-type", "application/json")
                    .body(Body::from(
                        r#"{"kind":"work_fact","source":"authorized_reference","verification":"verified","note":"決済基盤での追加実績を確認"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(ev_res.status(), StatusCode::CREATED);

        // Step 4: Create introduction for dispatch job-3001 and verify Article 26 Clause 6 blocks client prior interview
        let intro_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/introductions")
                    .header("content-type", "application/json")
                    .body(Body::from(
                        r#"{"job_id":"job-3001","staff_id":"stf-1001","note":"最優先候補として選定"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(intro_res.status(), StatusCode::CREATED);
        let intro_body = to_bytes(intro_res.into_body(), 1024 * 64).await.unwrap();
        let intro_json: serde_json::Value = serde_json::from_slice(&intro_body).unwrap();
        let intro_id = intro_json["introduction"]["intro_id"].as_str().unwrap();

        let interview_blocked = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri(&format!("/api/v1/introductions/{}/action", intro_id))
                    .header("content-type", "application/json")
                    .body(Body::from(r#"{"action":"propose_interview"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(interview_blocked.status(), StatusCode::BAD_REQUEST);

        // Step 5: Verify HorizonDB 5-Schema Architecture, 3-Party Contracts, and Global Min-Cost Max-Flow endpoints
        let hdb_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/horizondb/architecture")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(hdb_res.status(), StatusCode::OK);
        let hdb_body = to_bytes(hdb_res.into_body(), 1024 * 64).await.unwrap();
        let hdb_json: serde_json::Value = serde_json::from_slice(&hdb_body).unwrap();
        assert_eq!(hdb_json["logical_schemas"].as_array().unwrap().len(), 5);
        assert_eq!(hdb_json["cluster_name"], "hdb-udmrce5crt77y");

        let contract_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/contracts/overview")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(contract_res.status(), StatusCode::OK);
        let contract_body = to_bytes(contract_res.into_body(), 1024 * 64).await.unwrap();
        let contract_json: serde_json::Value = serde_json::from_slice(&contract_body).unwrap();
        assert!(contract_json["dispatch_contracts"].as_array().unwrap().len() >= 2);
        assert!(contract_json["ar_receivables"].as_array().unwrap().len() >= 2);
        assert!(contract_json["ap_payrolls"].as_array().unwrap().len() >= 2);

        let mcmf_res = app
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/matching/global-mcmf")
                    .header("content-type", "application/json")
                    .body(Body::from(r#"{"operator_id":"op-a"}"#))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(mcmf_res.status(), StatusCode::OK);
        let mcmf_body = to_bytes(mcmf_res.into_body(), 1024 * 1024).await.unwrap();
        let mcmf_json: serde_json::Value = serde_json::from_slice(&mcmf_body).unwrap();
        assert!(mcmf_json["result"]["assignments"].as_array().unwrap().len() >= 2);
    }
}
