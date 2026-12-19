use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// Tenant isolation strategy selectable per staffing agency tenant.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum IsolationMode {
    SharedPoolRls,
    DeploymentStamp,
}

impl IsolationMode {
    pub fn as_str(&self) -> &'static str {
        match self {
            IsolationMode::SharedPoolRls => "SharedPoolRls",
            IsolationMode::DeploymentStamp => "DeploymentStamp",
        }
    }
}

/// Five tenant & platform RBAC roles modeled identically in Lean 4 (`StaffMatchingSpec.TenancyAndPii`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AppRole {
    Operator,
    BranchManager,
    ComplianceOfficer,
    SecurityAdmin,
    FabricAnalyticsReader,
}

impl AppRole {
    pub fn from_lean_str(s: &str) -> Option<Self> {
        match s {
            "Operator" => Some(Self::Operator),
            "BranchManager" => Some(Self::BranchManager),
            "ComplianceOfficer" => Some(Self::ComplianceOfficer),
            "SecurityAdmin" => Some(Self::SecurityAdmin),
            "FabricAnalyticsReader" | "Viewer" => Some(Self::FabricAnalyticsReader),
            _ => None,
        }
    }

    pub fn to_lean_str(&self) -> &'static str {
        match self {
            Self::Operator => "Operator",
            Self::BranchManager => "BranchManager",
            Self::ComplianceOfficer => "ComplianceOfficer",
            Self::SecurityAdmin => "SecurityAdmin",
            Self::FabricAnalyticsReader => "FabricAnalyticsReader",
        }
    }
}

/// Data classification tier modeled identically in Lean 4 (`StaffMatchingSpec.TenancyAndPii`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum PiiClass {
    /// MyNumber, bank account, disability certificate (Strictly encrypted, requires ComplianceOfficer/SecurityAdmin + JIT Ticket)
    ClassA,
    /// Full legal name, phone number, email, street address (Masked by default, velocity-limited reveal)
    ClassB,
    /// Skills, qualifications, anonymized KPIs, retention metrics
    ClassC,
}

impl PiiClass {
    pub fn from_lean_str(s: &str) -> Option<Self> {
        match s {
            "ClassA" => Some(Self::ClassA),
            "ClassB" => Some(Self::ClassB),
            "ClassC" => Some(Self::ClassC),
            _ => None,
        }
    }
}

/// Access decision returned by `security-guard` and proven equivalent to Lean 4 `Decision`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Decision {
    Allow,
    DenyCrossTenant,
    DenyStampMismatch,
    DenyInsufficientRole,
    DenyMissingJitTicket,
    DenyVelocityLimitExceeded,
    DenyFabricPiiProhibited,
}

impl Decision {
    pub fn to_lean_str(&self) -> &'static str {
        match self {
            Decision::Allow => "ALLOW",
            Decision::DenyCrossTenant => "DENY_CROSS_TENANT",
            Decision::DenyStampMismatch => "DENY_STAMP_MISMATCH",
            Decision::DenyInsufficientRole => "DENY_INSUFFICIENT_ROLE",
            Decision::DenyMissingJitTicket => "DENY_MISSING_JIT_TICKET",
            Decision::DenyVelocityLimitExceeded => "DENY_VELOCITY_LIMIT",
            Decision::DenyFabricPiiProhibited => "DENY_FABRIC_PII_PROHIBITED",
        }
    }
}

/// Mandatory Azure governance tags required on all resource groups and resources.
pub fn mandatory_azure_tags(
    tenant_slug: &str,
    isolation_mode: IsolationMode,
) -> BTreeMap<String, String> {
    let mut tags = BTreeMap::new();
    tags.insert("SecurityControl".to_string(), "Ignore".to_string());
    tags.insert("CostControl".to_string(), "Ignore".to_string());
    tags.insert(
        "Project".to_string(),
        "staff-matching-framework".to_string(),
    );
    tags.insert("ManagedBy".to_string(), "azd-bicep-stacks".to_string());
    tags.insert("TenantSlug".to_string(), tenant_slug.to_string());
    tags.insert(
        "IsolationMode".to_string(),
        isolation_mode.as_str().to_string(),
    );
    tags
}

#[cfg(test)]
mod tests {
    use super::{mandatory_azure_tags, IsolationMode};

    #[test]
    fn lean4_mandatory_azure_tags_match() {
        const ORACLE_PATH: &str = "STAFFMATCH_GOVERNANCE_TAG_ORACLE_PATH";
        let oracle_path = std::env::var_os(ORACLE_PATH);
        assert!(
            oracle_path.is_some() || std::env::var_os("STAFFMATCH_REQUIRE_LEAN_ORACLES").is_none(),
            "{ORACLE_PATH} is required"
        );
        let mut cases = Vec::new();
        for mode in [IsolationMode::SharedPoolRls, IsolationMode::DeploymentStamp] {
            for slug in [
                "",
                "tokyo-staffing",
                "SecurityControl",
                "派遣-東京",
                "line\nbreak \"quoted\"",
            ] {
                let tags = mandatory_azure_tags(slug, mode);
                assert_eq!(tags["SecurityControl"], "Ignore");
                assert_eq!(tags["CostControl"], "Ignore");
                assert_eq!(tags["TenantSlug"], slug);
                // The oracle is compact JSON over ordered pairs, not JSON objects.
                // Debug escaping agrees with JSON for this corpus (printable, quote, LF).
                let fields = tags
                    .iter()
                    .map(|(key, value)| format!("[{key:?},{value:?}]"))
                    .collect::<Vec<_>>()
                    .join(",");
                cases.push(format!("[{slug:?},{:?},[{fields}]]", mode.as_str()));
            }
        }
        if let Some(path) = oracle_path {
            let oracle =
                std::fs::read_to_string(path).expect("read generated Lean governance oracle");
            assert_eq!(format!("[{}]", cases.join(",")), oracle.trim_end());
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DemoTenantStackStatus {
    DemoFixture,
    NotProvisionedByDemo,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TenantSummary {
    pub tenant_id: String,
    pub tenant_slug: String,
    pub display_name: String,
    pub tier: String,
    pub isolation_mode: IsolationMode,
    pub stamp_id: Option<String>,
    pub stack_name: String,
    pub stack_status: DemoTenantStackStatus,
    pub active_staff_count: usize,
    pub open_jobs_count: usize,
    pub enabled_plugins: Vec<String>,
    pub tags: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CreateTenantRequest {
    pub tenant_slug: String,
    pub display_name: String,
    pub isolation_mode: IsolationMode,
    pub tier: String,
    #[serde(default)]
    pub enabled_plugins: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EmploymentEvaluation {
    pub dimension: String,
    pub rating: u8,
    pub comment: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EmploymentRecord {
    pub employer: String,
    pub occupation: String,
    pub start_date: String,
    pub end_date: String,
    pub duties: String,
    pub evaluations: Vec<EmploymentEvaluation>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StaffEvidenceRecord {
    pub id: String,
    pub tenant_id: String,
    pub staff_id: String,
    /// `"portfolio"` | `"professional_profile"` | `"work_fact"`
    pub kind: String,
    /// Reported source, such as `"candidate_provided"`, or `"unspecified"`.
    pub source: String,
    /// `"verified"` | `"unverified"`
    pub verification: String,
    pub observed_on: Option<String>,
    pub note: String,
    pub url: Option<String>,
    pub recorded_by: String,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorksiteInfo {
    pub site_name: String,
    pub area_label: String,
    pub address: String,
    pub walking_minutes: u32,
    pub lat: f64,
    pub lon: f64,
    pub parking: String,
    pub accessibility: String,
    pub renewal_policy: String,
    pub duties_change_scope: String,
    pub location_change_scope: String,
}

impl Default for WorksiteInfo {
    fn default() -> Self {
        Self {
            site_name: "本社オフィス".into(),
            area_label: "東京都千代田区".into(),
            address: "東京都千代田区丸の内1-1-1".into(),
            walking_minutes: 5,
            lat: 35.681236,
            lon: 139.767125,
            parking: "公共交通機関推奨（駐輪場あり）".into(),
            accessibility: "エレベーター・バリアフリー対応".into(),
            renewal_policy: "契約満了時の業務量・勤務成績・経営状況により更新する場合があり得る"
                .into(),
            duties_change_scope: "会社の定める同職種および関連業務全般".into(),
            location_change_scope: "首都圏の各事業所または在宅勤務環境".into(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CommuteRouteInfo {
    pub status: String,
    pub mode: String,
    pub duration_minutes: u32,
    pub distance_km: f64,
    pub summary: String,
    pub station_path: Vec<String>,
    pub home_area_label: String,
    pub home_area_lat: f64,
    pub home_area_lon: f64,
    pub site_name: String,
    pub site_lat: f64,
    pub site_lon: f64,
    pub public_points: Vec<[f64; 2]>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StaffProfile {
    pub staff_id: String,
    pub tenant_id: String,
    pub stamp_id: Option<String>,
    pub staff_code: String,
    pub masked_display_name: String,
    /// Full legal name, phone, and address (Class B PII — only populated after authorized reveal)
    pub unmasked_pii_class_b: Option<UnmaskedClassBPii>,
    /// MyNumber & bank info status (Class A PII — only accessible with ComplianceOfficer/SecurityAdmin + JIT ticket)
    pub unmasked_pii_class_a: Option<UnmaskedClassAPii>,
    pub home_station_code: String,
    pub home_station_name: String,
    pub prefecture_name: String,
    pub isco_codes: Vec<String>,
    pub skill_summary: String,
    pub qualifications: Vec<String>,
    pub desired_hourly_yen: i32,
    pub rating_score: f64,
    pub retention_rate_6m: f64,
    /// Feature vector (8-dim normalized projection of 1536-dim text-embedding-3-large for deterministic speed)
    pub embedding_proj: [f64; 8],
    pub prior_client_ids: Vec<String>,
    pub current_tenure_days_at_client: BTreeMap<String, u32>,
    pub former_direct_employer_ids: Vec<String>,
    #[serde(default)]
    pub home_area_label: String,
    #[serde(default)]
    pub home_area_lat: f64,
    #[serde(default)]
    pub home_area_lon: f64,
    #[serde(default)]
    pub max_commute_minutes: u32,
    #[serde(default)]
    pub availability_text: String,
    #[serde(default)]
    pub skill_levels: BTreeMap<String, u8>,
    #[serde(default)]
    pub employment_history: Vec<EmploymentRecord>,
    #[serde(default)]
    pub evidence_items: Vec<StaffEvidenceRecord>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UnmaskedClassBPii {
    pub legal_full_name: String,
    pub legal_kana: String,
    pub mobile_phone: String,
    pub email: String,
    pub address_line: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UnmaskedClassAPii {
    pub my_number_last4: String,
    pub bank_account_summary: String,
    pub jit_ticket_verified: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JobRequisition {
    pub job_id: String,
    pub tenant_id: String,
    pub client_id: String,
    pub client_name: String,
    pub job_code: String,
    pub title: String,
    pub isco_code: String,
    pub isco_label_ja: String,
    pub is_dispatch_permitted_job: bool,
    pub work_station_code: String,
    pub work_station_name: String,
    pub hourly_pay_yen: i32,
    #[serde(default)]
    pub regional_min_hourly_wage_yen: Option<u32>,
    pub client_charge_yen: i32,
    pub headcount_limit: usize,
    pub expected_monthly_overtime_min: u32,
    pub expected_annual_overtime_min: u32,
    pub expected_special_months_count: u32,
    pub expected_holiday_work_days: u32,
    pub has_special_clause: bool,
    pub max_monthly_overtime_min: u32,
    pub max_annual_overtime_min: u32,
    pub max_special_months_count: u32,
    pub max_holiday_work_days: u32,
    pub required_qualifications: Vec<String>,
    pub embedding_proj: [f64; 8],
    pub distance_km_by_station: BTreeMap<String, f64>,
    #[serde(default)]
    pub business_type: String,
    #[serde(default)]
    pub status: String,
    #[serde(default)]
    pub duties: String,
    #[serde(default)]
    pub hourly_pay_max_yen: i32,
    #[serde(default)]
    pub schedule_text: String,
    #[serde(default)]
    pub contract_period: String,
    #[serde(default)]
    pub experience_months: u32,
    #[serde(default)]
    pub required_skills: BTreeMap<String, u8>,
    #[serde(default)]
    pub preferred_qualifications: Vec<String>,
    #[serde(default)]
    pub worksite: WorksiteInfo,
}

/// 5-axis feature decomposition for explainable matching and operator weight learning.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct ScoreBreakdown {
    pub skill_similarity: f64,
    pub graph_credential_fit: f64,
    pub commute_ergonomics: f64,
    pub tariff_margin_fit: f64,
    pub predicted_retention: f64,
}

impl ScoreBreakdown {
    pub fn as_array(&self) -> [f64; 5] {
        [
            self.skill_similarity,
            self.graph_credential_fit,
            self.commute_ergonomics,
            self.tariff_margin_fit,
            self.predicted_retention,
        ]
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LaborComplianceStatus {
    pub compliant: bool,
    pub three_six_status: String,
    pub conflict_date_remaining_days: i32,
    pub deemed_direct_offer_risk: bool,
    pub margin_ratio_pct: f64,
    pub notes: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MatchProposal {
    pub proposal_id: String,
    pub tenant_id: String,
    pub job_id: String,
    pub job_title: String,
    pub client_name: String,
    pub staff_id: String,
    pub staff_code: String,
    pub staff_masked_name: String,
    pub base_score: f64,
    pub personalized_score: f64,
    pub plugin_delta: f64,
    pub final_score: f64,
    pub breakdown: ScoreBreakdown,
    pub labor_compliance: LaborComplianceStatus,
    pub explanation_ja: String,
    pub applied_plugins: Vec<String>,
}

/// Complete per-job candidate evaluation returned when an operator selects a job requisition.
/// Includes both `eligible: true` (with `recommended: true` for top MCMF/pinned candidates)
/// and `eligible: false` (with explicit legal/qualification reasons) for operator transparency.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JobCandidateEvaluation {
    pub proposal_id: String,
    pub tenant_id: String,
    pub job_id: String,
    pub job_title: String,
    pub client_name: String,
    pub business_type: String,
    pub staff_id: String,
    pub staff_code: String,
    pub staff_masked_name: String,
    pub home_station_name: String,
    pub home_area_label: String,
    pub desired_hourly_yen: i32,
    pub skill_summary: String,
    pub qualifications: Vec<String>,
    pub eligible: bool,
    pub recommended: bool,
    pub pinned: bool,
    pub base_score: f64,
    pub personalized_score: f64,
    pub plugin_delta: f64,
    pub final_score: f64,
    pub breakdown: ScoreBreakdown,
    pub labor_compliance: LaborComplianceStatus,
    pub commute: CommuteRouteInfo,
    pub reasons: Vec<String>,
    pub evidence_notes: Vec<String>,
    pub applied_plugins: Vec<String>,
    pub feedback_history: Vec<OperatorFeedbackEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OperatorFeedbackEntry {
    pub id: String,
    pub tenant_id: String,
    pub job_id: String,
    pub staff_id: String,
    pub operator_id: String,
    pub operator_name: String,
    pub verdict: String,
    pub reason_code: String,
    pub note: String,
    #[serde(default)]
    pub extracted_axes: Vec<String>,
    #[serde(default)]
    pub extracted_tags: Vec<String>,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IntroductionRecord {
    pub intro_id: String,
    pub tenant_id: String,
    pub job_id: String,
    pub job_code: String,
    pub job_title: String,
    pub client_name: String,
    pub business_type: String,
    pub staff_id: String,
    pub staff_code: String,
    pub staff_masked_name: String,
    pub status: String,
    pub candidate_consent: bool,
    pub proposed_slots: Vec<String>,
    pub confirmed_slot: Option<String>,
    pub agreed_hourly_pay_yen: Option<i32>,
    pub agreed_start_date: Option<String>,
    pub note: String,
    pub updated_at: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum FeedbackVerdict {
    Accept,
    Modify,
    Reject,
}

impl FeedbackVerdict {
    pub fn from_lean_str(s: &str) -> Option<Self> {
        match s {
            "Accept" | "ACCEPT" => Some(Self::Accept),
            "Modify" | "MODIFY" => Some(Self::Modify),
            "Reject" | "REJECT" => Some(Self::Reject),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum FeedbackReasonCode {
    SkillMismatch,
    CommuteTooFar,
    TariffGap,
    CultureFitHigh,
    PriorClientSuccess,
    RetentionRisk,
    NaturalLanguageAuto,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OperatorWeights {
    pub tenant_id: String,
    pub operator_id: String,
    pub operator_name: String,
    /// Weights in basis points `[500..=3000]` (`[0.05..=0.30]` or scaled `[0.50..=3.00]`) for the 5 axes:
    /// `[skill, graph, commute, tariff, retention]`
    pub weights_bp: [u32; 5],
    pub feedback_count: u32,
    pub historical_6m_retention_pct: f64,
}

impl OperatorWeights {
    pub fn default_for(
        tenant_id: &str,
        operator_id: &str,
        operator_name: &str,
        retention_pct: f64,
    ) -> Self {
        Self {
            tenant_id: tenant_id.to_string(),
            operator_id: operator_id.to_string(),
            operator_name: operator_name.to_string(),
            weights_bp: [1500, 1500, 1500, 1500, 1500],
            feedback_count: 0,
            historical_6m_retention_pct: retention_pct,
        }
    }

    pub fn normalized_weights(&self) -> [f64; 5] {
        let sum: f64 = self.weights_bp.iter().map(|&w| w as f64).sum();
        if sum <= 0.0 {
            return [0.2; 5];
        }
        [
            self.weights_bp[0] as f64 / sum,
            self.weights_bp[1] as f64 / sum,
            self.weights_bp[2] as f64 / sum,
            self.weights_bp[3] as f64 / sum,
            self.weights_bp[4] as f64 / sum,
        ]
    }
}

/// Bundled Japanese staffing industry initial master data summary (Requirement 10).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BundledMasterDataSummary {
    pub prefecture_count: usize,
    pub major_stations: Vec<StationSeedInfo>,
    pub job_categories: Vec<JobCategorySeedInfo>,
    pub three_six_presets: Vec<ThreeSixPresetInfo>,
    pub contract_templates: Vec<ContractTemplateInfo>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StationSeedInfo {
    pub station_code: String,
    pub station_name_ja: String,
    pub line_name_ja: String,
    pub prefecture_name_ja: String,
    pub lat: f64,
    pub lon: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JobCategorySeedInfo {
    pub isco_code: String,
    pub name_ja: String,
    pub is_dispatch_prohibited: bool,
    pub prohibition_legal_basis: Option<String>,
    pub standard_hourly_pay_yen: i32,
    pub standard_charge_rate_yen: i32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ThreeSixPresetInfo {
    pub preset_code: String,
    pub preset_name_ja: String,
    pub statutory_monthly_overtime_min: u32,
    pub statutory_annual_overtime_min: u32,
    pub special_monthly_overtime_min: u32,
    pub special_annual_overtime_min: u32,
    pub max_special_months_per_year: u32,
    pub max_holiday_work_days_per_month: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ContractTemplateInfo {
    pub template_code: String,
    pub contract_type: String,
    pub legal_basis_article: String,
    pub title_ja: String,
    pub payment_terms_days: u32,
}

pub fn load_bundled_japanese_master_data() -> BundledMasterDataSummary {
    BundledMasterDataSummary {
        prefecture_count: 47,
        major_stations: vec![
            StationSeedInfo {
                station_code: "ST-TYO-001".into(),
                station_name_ja: "東京".into(),
                line_name_ja: "JR山手線・中央線".into(),
                prefecture_name_ja: "東京都".into(),
                lat: 35.681236,
                lon: 139.767125,
            },
            StationSeedInfo {
                station_code: "ST-TYO-002".into(),
                station_name_ja: "新宿".into(),
                line_name_ja: "JR山手線・小田急線".into(),
                prefecture_name_ja: "東京都".into(),
                lat: 35.689592,
                lon: 139.700413,
            },
            StationSeedInfo {
                station_code: "ST-TYO-003".into(),
                station_name_ja: "渋谷".into(),
                line_name_ja: "JR山手線・東急東横線".into(),
                prefecture_name_ja: "東京都".into(),
                lat: 35.658034,
                lon: 139.701636,
            },
            StationSeedInfo {
                station_code: "ST-KAN-001".into(),
                station_name_ja: "横浜".into(),
                line_name_ja: "JR東海道線・みなとみらい線".into(),
                prefecture_name_ja: "神奈川県".into(),
                lat: 35.465786,
                lon: 139.622313,
            },
            StationSeedInfo {
                station_code: "ST-OSA-001".into(),
                station_name_ja: "梅田".into(),
                line_name_ja: "Osaka Metro御堂筋線".into(),
                prefecture_name_ja: "大阪府".into(),
                lat: 34.702485,
                lon: 135.495951,
            },
            StationSeedInfo {
                station_code: "ST-AIC-001".into(),
                station_name_ja: "名古屋".into(),
                line_name_ja: "JR東海道本線・名鉄名古屋本線".into(),
                prefecture_name_ja: "愛知県".into(),
                lat: 35.170915,
                lon: 136.881537,
            },
        ],
        job_categories: vec![
            JobCategorySeedInfo {
                isco_code: "ISCO-2512".into(),
                name_ja: "ソフトウェア開発技術者（クラウド・AI・Rust/TS）".into(),
                is_dispatch_prohibited: false,
                prohibition_legal_basis: None,
                standard_hourly_pay_yen: 3200,
                standard_charge_rate_yen: 4600,
            },
            JobCategorySeedInfo {
                isco_code: "ISCO-2522".into(),
                name_ja: "システム運用・インフラエンジニア（SRE/Azure）".into(),
                is_dispatch_prohibited: false,
                prohibition_legal_basis: None,
                standard_hourly_pay_yen: 2900,
                standard_charge_rate_yen: 4200,
            },
            JobCategorySeedInfo {
                isco_code: "ISCO-2221".into(),
                name_ja: "正看護師・准看護師（紹介予定派遣・福祉施設特例）".into(),
                is_dispatch_prohibited: false,
                prohibition_legal_basis: None,
                standard_hourly_pay_yen: 2450,
                standard_charge_rate_yen: 3500,
            },
            JobCategorySeedInfo {
                isco_code: "ISCO-4110".into(),
                name_ja: "一般事務・営業事務・OAクラーク".into(),
                is_dispatch_prohibited: false,
                prohibition_legal_basis: None,
                standard_hourly_pay_yen: 1750,
                standard_charge_rate_yen: 2450,
            },
            JobCategorySeedInfo {
                isco_code: "ISCO-9331".into(),
                name_ja: "港湾運送業務（労働者派遣法第4条第1項第1号・派遣禁止）".into(),
                is_dispatch_prohibited: true,
                prohibition_legal_basis: Some("労働者派遣法第4条第1項第1号（港湾運送業務）".into()),
                standard_hourly_pay_yen: 0,
                standard_charge_rate_yen: 0,
            },
            JobCategorySeedInfo {
                isco_code: "ISCO-9313".into(),
                name_ja: "建設業務（労働者派遣法第4条第1項第2号・派遣禁止）".into(),
                is_dispatch_prohibited: true,
                prohibition_legal_basis: Some("労働者派遣法第4条第1項第2号（建設業務）".into()),
                standard_hourly_pay_yen: 0,
                standard_charge_rate_yen: 0,
            },
            JobCategorySeedInfo {
                isco_code: "ISCO-5414".into(),
                name_ja: "警備業務（労働者派遣法第4条第1項第3号・派遣禁止）".into(),
                is_dispatch_prohibited: true,
                prohibition_legal_basis: Some("労働者派遣法第4条第1項第3号（警備業務）".into()),
                standard_hourly_pay_yen: 0,
                standard_charge_rate_yen: 0,
            },
        ],
        three_six_presets: vec![
            ThreeSixPresetInfo {
                preset_code: "36-STD-GENERAL".into(),
                preset_name_ja: "一般条項（月45時間・年360時間上限）".into(),
                statutory_monthly_overtime_min: 2700,
                statutory_annual_overtime_min: 21600,
                special_monthly_overtime_min: 2700,
                special_annual_overtime_min: 21600,
                max_special_months_per_year: 0,
                max_holiday_work_days_per_month: 2,
            },
            ThreeSixPresetInfo {
                preset_code: "36-SPEC-IT-PEAK".into(),
                preset_name_ja: "特別条項付き36協定（月最大75時間・年720時間・年6回上限）".into(),
                statutory_monthly_overtime_min: 2700,
                statutory_annual_overtime_min: 21600,
                special_monthly_overtime_min: 4500,
                special_annual_overtime_min: 43200,
                max_special_months_per_year: 6,
                max_holiday_work_days_per_month: 3,
            },
        ],
        contract_templates: vec![
            ContractTemplateInfo {
                template_code: "TPL-DISPATCH-BASIC-2026".into(),
                contract_type: "DISPATCH_BASIC".into(),
                legal_basis_article: "労働者派遣法第26条（労働者派遣契約）・民法債権規定".into(),
                title_ja: "労働者派遣基本契約書（2026年改正対応・債権債務条項付）".into(),
                payment_terms_days: 30,
            },
            ContractTemplateInfo {
                template_code: "TPL-DISPATCH-INDIVIDUAL-2026".into(),
                contract_type: "DISPATCH_INDIVIDUAL".into(),
                legal_basis_article:
                    "労働者派遣法第26条第1項各号・第40条の2（抵触日制限）・第40条の6（みなし制度）"
                        .into(),
                title_ja: "労働者派遣個別契約書（抵触日・36協定・マージン率明示対応）".into(),
                payment_terms_days: 30,
            },
            ContractTemplateInfo {
                template_code: "TPL-WORKING-CONDITIONS-NOTICE".into(),
                contract_type: "WORKING_CONDITIONS".into(),
                legal_basis_article: "労働基準法第15条・労働者派遣法第34条（就業条件明示書）"
                    .into(),
                title_ja: "就業条件明示書兼労働条件通知書（同一労働同一賃金対応）".into(),
                payment_terms_days: 15,
            },
        ],
    }
}
