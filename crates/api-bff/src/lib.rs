#![cfg_attr(all(test, coverage_nightly), feature(coverage_attribute))]

pub mod auth;
pub mod demo;
pub mod horizondb_repo;
mod production;
pub mod repository;
pub mod seed_data;

use auth::{
    authenticate_request, AuthError, AuthenticatedPrincipal, ExecutionMode, DEFAULT_DEV_AUTH_SECRET,
};
use axum::{
    extract::{Path, Query, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::{delete, get, post},
    Json, Router,
};
use horizondb_repo::{HorizonDbRepository, REQUIRED_HORIZON_SCHEMAS};
use repository::{evaluate_repository_readiness, RepositoryReadiness};
use serde::{Deserialize, Serialize};
use staff_matching_domain::{
    load_bundled_japanese_master_data, mandatory_azure_tags, AppRole, CreateTenantRequest,
    Decision, DemoTenantStackStatus, FeedbackReasonCode, FeedbackVerdict, IntroductionRecord,
    IsolationMode, JobCandidateEvaluation, JobRequisition, OperatorFeedbackEntry, OperatorWeights,
    PiiClass, StaffEvidenceRecord, StaffProfile, TenantSummary,
};
use staff_matching_feedback_learning::{apply_operator_feedback_with_note, FeedbackUpdateResult};
use staff_matching_security_guard::{AccessContext, AuditLedger, VelocityLimiter};
use staff_matching_solver::{
    benchmark_parallel_mcmf, evaluate_candidate_features, evaluate_job_candidates,
    is_candidate_eligible, meets_job_minimum_wage, rank_demo_proposals,
    solve_incremental_component, solve_tenant_global_matching, DemoOperatorScoring,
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
    pub execution_mode: ExecutionMode,
    pub auth_secret: String,
    pub tenants: Arc<RwLock<Vec<TenantSummary>>>,
    pub staff: Arc<RwLock<Vec<StaffProfile>>>,
    pub jobs: Arc<RwLock<Vec<JobRequisition>>>,
    pub operator_weights: Arc<RwLock<BTreeMap<String, OperatorWeights>>>,
    pub feedback_history: Arc<RwLock<Vec<OperatorFeedbackEntry>>>,
    pub introductions: Arc<RwLock<Vec<IntroductionRecord>>>,
    pub velocity_limiter: VelocityLimiter,
    pub audit_ledger: AuditLedger,
    pub wasm_sandbox: WasmPluginSandbox,
    pub demo_mcmf_sample: Option<GlobalMcmfSummary>,
    pub horizon_repo: HorizonDbRepository,
}

impl Default for AppState {
    fn default() -> Self {
        Self::new_seeded()
    }
}

impl AppState {
    /// Initializes the isolated demo dataset, never the production backend.
    pub fn new_seeded() -> Self {
        let dataset = demo::build_demo_dataset();
        let mcmf_bench = benchmark_parallel_mcmf(10_000, 1_000);
        Self {
            execution_mode: ExecutionMode::Demo,
            auth_secret: DEFAULT_DEV_AUTH_SECRET.to_string(),
            tenants: Arc::new(RwLock::new(dataset.tenants)),
            staff: Arc::new(RwLock::new(dataset.staff)),
            jobs: Arc::new(RwLock::new(dataset.jobs)),
            operator_weights: Arc::new(RwLock::new(dataset.operator_weights)),
            feedback_history: Arc::new(RwLock::new(dataset.feedback_history)),
            introductions: Arc::new(RwLock::new(dataset.introductions)),
            velocity_limiter: VelocityLimiter::new(20),
            audit_ledger: AuditLedger::new(),
            wasm_sandbox: WasmPluginSandbox::new(),
            demo_mcmf_sample: Some(mcmf_bench),
            horizon_repo: HorizonDbRepository::from_env(),
        }
    }

    /// Initializes strict `ExecutionMode::Production` BFF state without synthetic demo fallback.
    pub fn new_production(
        horizon_repo: HorizonDbRepository,
        auth_secret: impl Into<String>,
    ) -> Result<Self, &'static str> {
        let auth_secret = auth_secret.into();
        if auth_secret.trim().len() < 32 || auth_secret.trim() == DEFAULT_DEV_AUTH_SECRET {
            return Err("Production requires a dedicated BFF_AUTH_SECRET of at least 32 bytes");
        }
        Ok(Self {
            execution_mode: ExecutionMode::Production,
            auth_secret,
            tenants: Arc::new(RwLock::new(Vec::new())),
            staff: Arc::new(RwLock::new(Vec::new())),
            jobs: Arc::new(RwLock::new(Vec::new())),
            operator_weights: Arc::new(RwLock::new(BTreeMap::new())),
            feedback_history: Arc::new(RwLock::new(Vec::new())),
            introductions: Arc::new(RwLock::new(Vec::new())),
            velocity_limiter: VelocityLimiter::new(20),
            audit_ledger: AuditLedger::new(),
            wasm_sandbox: WasmPluginSandbox::new(),
            demo_mcmf_sample: None,
            horizon_repo,
        })
    }

    pub fn authenticate(
        &self,
        headers: &HeaderMap,
        explicit_tenant_param: Option<&str>,
    ) -> Result<AuthenticatedPrincipal, AuthError> {
        authenticate_request(
            headers,
            explicit_tenant_param,
            self.execution_mode,
            &self.auth_secret,
        )
    }

    fn demo_weights_for(&self, tenant_id: &str, operator_id: &str) -> OperatorWeights {
        let weights = self.operator_weights.read().expect("op lock");
        Self::select_demo_weights(&weights, tenant_id, operator_id)
    }

    fn demo_feedback_snapshot(
        &self,
        tenant_id: &str,
        operator_id: &str,
    ) -> (OperatorWeights, Vec<OperatorFeedbackEntry>) {
        // Match the writer's lock order so both reads reflect the same feedback revision.
        let weights = self.operator_weights.read().expect("op lock");
        let history = self.feedback_history.read().expect("feedback lock");
        (
            Self::select_demo_weights(&weights, tenant_id, operator_id),
            history
                .iter()
                .filter(|entry| entry.tenant_id == tenant_id)
                .cloned()
                .collect(),
        )
    }

    fn select_demo_weights(
        weights: &BTreeMap<String, OperatorWeights>,
        tenant_id: &str,
        operator_id: &str,
    ) -> OperatorWeights {
        weights
            .get(operator_id)
            .filter(|op| op.tenant_id == tenant_id)
            .cloned()
            .unwrap_or_else(|| {
                OperatorWeights::default_for(tenant_id, operator_id, "標準オペレーター", 90.0)
            })
    }
}

pub fn build_app(state: AppState) -> Router {
    if state.execution_mode == ExecutionMode::Production {
        return production::router().with_state(state);
    }

    let web_dir =
        std::env::var("WEB_PORTAL_DIR").unwrap_or_else(|_| "apps/web-portal/dist".to_string());

    Router::new()
        .route("/api/v1/health", get(health_handler))
        .route("/api/v1/readyz", get(readyz_handler))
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
    pub execution_mode: ExecutionMode,
    pub version: String,
    pub horizon_db_target_engine: &'static str,
    pub horizon_db_cluster_resource_id: Option<String>,
    pub horizon_db_cluster_state: Option<String>,
    pub horizon_db_wire_connection_state: String,
    pub horizon_db_expected_schemas: &'static [&'static str],
    pub lean4_verified_invariants: Vec<String>,
    pub mandatory_azure_tags: BTreeMap<String, String>,
    pub audit_chain_intact: bool,
}

async fn health_handler(State(state): State<AppState>) -> Json<HealthResponse> {
    let wire_state = state
        .horizon_repo
        .describe_wire_state(state.execution_mode)
        .await;
    Json(HealthResponse {
        status: "ok".into(),
        execution_mode: state.execution_mode,
        version: env!("CARGO_PKG_VERSION").into(),
        horizon_db_target_engine: "Azure HorizonDB PostgreSQL 17",
        horizon_db_cluster_resource_id: None,
        horizon_db_cluster_state: None,
        horizon_db_wire_connection_state: wire_state,
        horizon_db_expected_schemas: &REQUIRED_HORIZON_SCHEMAS,
        lean4_verified_invariants: vec![
            "INV-TENANT-01 (SharedPoolRls / DeploymentStamp Isolation)".into(),
            "INV-PII-02 (5-Role RBAC + JIT Ticket + 20/15m Velocity Cap)".into(),
            "INV-LABOR-03 (36 Agreement + 3-Year Conflict Date + Prohibited Job Filter)".into(),
            "INV-LEARN-04 (Monotone Operator Weight Update in [500bp, 3000bp])".into(),
            "INV-WASM-05 (Wasm Component Sandbox Score Clamp in [-0.15, +0.15])".into(),
            "INV-AUTH-07 (Production Principal Binding & Anti-Spoofing)".into(),
        ],
        mandatory_azure_tags: BTreeMap::from([
            ("SecurityControl".into(), "Ignore".into()),
            ("CostControl".into(), "Ignore".into()),
        ]),
        audit_chain_intact: state.audit_ledger.verify_integrity(),
    })
}

async fn readyz_handler(State(state): State<AppState>) -> (StatusCode, Json<RepositoryReadiness>) {
    let readiness = evaluate_repository_readiness(&state.horizon_repo, state.execution_mode).await;
    let status = if readiness.ready {
        StatusCode::OK
    } else {
        StatusCode::SERVICE_UNAVAILABLE
    };
    (status, Json(readiness))
}

async fn horizondb_architecture_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<TenantFilterQuery>,
) -> Result<Json<horizondb_repo::HorizonDbCoreStatus>, AuthError> {
    let principal = state.authenticate(&headers, q.tenant_id.as_deref())?;
    let wire_state = state
        .horizon_repo
        .describe_wire_state(state.execution_mode)
        .await;
    let status = state
        .horizon_repo
        .build_demo_architecture(&principal.tenant_id, &wire_state);
    Ok(Json(status))
}

async fn contracts_overview_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<TenantFilterQuery>,
) -> Result<Json<horizondb_repo::ContractFinanceOverview>, AuthError> {
    let principal = state.authenticate(&headers, q.tenant_id.as_deref())?;
    let overview = state
        .horizon_repo
        .build_contract_finance_overview(&principal.tenant_id);
    Ok(Json(overview))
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
) -> Result<Json<serde_json::Value>, AuthError> {
    let principal = state.authenticate(&headers, req.tenant_id.as_deref())?;
    let caller_tenant = principal.tenant_id;
    let operator_id = req.operator_id.unwrap_or(principal.principal_id);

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
    let op_weights = state.demo_weights_for(&caller_tenant, &operator_id);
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

    Ok(Json(serde_json::json!({
        "tenant_id": caller_tenant,
        "operator_id": operator_id,
        "solver_pipeline": "Demo in-memory candidate graph / component MCMF",
        "result": global_result
    })))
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
    pub stack_plan: DemoTenantStackPlan,
}

#[derive(Debug, Serialize)]
pub struct DemoTenantStackPlan {
    pub stack_name: String,
    pub isolation_mode: IsolationMode,
    pub bicep_template_path: &'static str,
    pub deployment_scope: &'static str,
}

async fn create_tenant_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<CreateTenantRequest>,
) -> Result<Response, AuthError> {
    require_demo_admin(&state, &headers)?;
    let slug = req.tenant_slug.trim();
    let name = req.display_name.trim();
    if name.is_empty()
        || slug.is_empty()
        || slug.len() > 48
        || slug.starts_with('-')
        || slug.ends_with('-')
        || !slug
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    {
        return Ok((
            StatusCode::UNPROCESSABLE_ENTITY,
            Json(serde_json::json!({"error": "INVALID_DEMO_TENANT"})),
        )
            .into_response());
    }

    let mut tenants = state.tenants.write().expect("tenants write lock");
    if tenants.iter().any(|tenant| tenant.tenant_slug == slug) {
        return Ok((
            StatusCode::CONFLICT,
            Json(serde_json::json!({"error": "DEMO_TENANT_SLUG_EXISTS"})),
        )
            .into_response());
    }
    let tenant_id = uuid::Uuid::new_v4().to_string();
    let stamp_id = match req.isolation_mode {
        IsolationMode::SharedPoolRls => None,
        IsolationMode::DeploymentStamp => Some(format!("stamp-{slug}")),
    };
    let (bicep_template_path, deployment_scope) = match req.isolation_mode {
        IsolationMode::SharedPoolRls => ("infra/stacks/tenant-shared-rls.bicep", "resource_group"),
        IsolationMode::DeploymentStamp => ("infra/stacks/tenant-stamp.bicep", "subscription"),
    };
    let stack_plan = DemoTenantStackPlan {
        stack_name: format!("stack-tenant-{slug}"),
        isolation_mode: req.isolation_mode,
        bicep_template_path,
        deployment_scope,
    };
    let summary = TenantSummary {
        tenant_id,
        tenant_slug: slug.to_string(),
        display_name: name.to_string(),
        tier: req.tier,
        isolation_mode: req.isolation_mode,
        stamp_id,
        stack_name: stack_plan.stack_name.clone(),
        stack_status: DemoTenantStackStatus::NotProvisionedByDemo,
        active_staff_count: 0,
        open_jobs_count: 0,
        enabled_plugins: if req.enabled_plugins.is_empty() {
            vec!["it-cloud-cert-accelerator".into()]
        } else {
            req.enabled_plugins
        },
        tags: mandatory_azure_tags(slug, req.isolation_mode),
    };
    tenants.push(summary.clone());
    Ok((
        StatusCode::CREATED,
        Json(CreateTenantResponse {
            tenant: summary,
            stack_plan,
        }),
    )
        .into_response())
}

async fn delete_tenant_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(tenant_id): Path<String>,
) -> Result<impl IntoResponse, AuthError> {
    require_demo_admin(&state, &headers)?;
    let mut guard = state.tenants.write().expect("tenants write lock");
    let Some(index) = guard
        .iter()
        .position(|tenant| tenant.tenant_id == tenant_id)
        .or_else(|| {
            guard
                .iter()
                .position(|tenant| tenant.tenant_slug == tenant_id)
        })
    else {
        return Ok((
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({
                "deleted": false,
                "error": "DEMO_TENANT_NOT_FOUND"
            })),
        ));
    };
    if guard[index].stack_status == DemoTenantStackStatus::DemoFixture {
        return Ok((
            StatusCode::CONFLICT,
            Json(serde_json::json!({
                "deleted": false,
                "error": "DEMO_FIXTURE_CANNOT_BE_REMOVED"
            })),
        ));
    }
    let removed = guard.remove(index);
    Ok((
        StatusCode::OK,
        Json(serde_json::json!({
            "deleted": true,
            "tenant_id": removed.tenant_id,
            "scope": "demo_registry"
        })),
    ))
}

fn require_demo_admin(state: &AppState, headers: &HeaderMap) -> Result<(), AuthError> {
    if state.authenticate(headers, None)?.role != AppRole::SecurityAdmin {
        return Err(AuthError::InsufficientRole);
    }
    Ok(())
}

#[derive(Debug, Serialize)]
pub struct SaasMetricsResponse {
    pub active_tenants: usize,
    pub shared_pool_rls_tenants: usize,
    pub dedicated_stamp_tenants: usize,
    pub diskann_recall_p95_ms: Option<f64>,
    pub demo_mcmf_sample: Option<GlobalMcmfSummary>,
    pub audit_chain_verified: bool,
    pub total_audit_events: usize,
    pub demo_denied_reveal_requests_since_start: usize,
    pub sentinel_pii_alerts_last_24h: Option<usize>,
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
    let audit = state.audit_ledger.summary();
    Json(SaasMetricsResponse {
        active_tenants: tenants.len(),
        shared_pool_rls_tenants: shared_count,
        dedicated_stamp_tenants: stamp_count,
        diskann_recall_p95_ms: None,
        demo_mcmf_sample: state.demo_mcmf_sample.clone(),
        audit_chain_verified: audit.verified,
        total_audit_events: audit.total_records,
        demo_denied_reveal_requests_since_start: audit.denied_records,
        sentinel_pii_alerts_last_24h: None,
    })
}

async fn master_summary_handler() -> Json<staff_matching_domain::BundledMasterDataSummary> {
    Json(load_bundled_japanese_master_data())
}

#[derive(Debug, Deserialize)]
pub struct TenantFilterQuery {
    pub tenant_id: Option<String>,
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
) -> Result<Json<serde_json::Value>, AuthError> {
    let principal = state.authenticate(&headers, q.tenant_id.as_deref())?;
    let caller_tenant = principal.tenant_id;
    let caller_role = principal.role;
    let kw = q.q.as_deref().unwrap_or("").trim().to_lowercase();
    let occ = q.occupation.as_deref().unwrap_or("").trim().to_lowercase();
    let staff_guard = state.staff.read().expect("staff lock");
    let filtered_orig: Vec<StaffProfile> = staff_guard
        .iter()
        .filter(|s| s.tenant_id == caller_tenant)
        .filter(|s| {
            if occ.is_empty() || occ == "all" {
                true
            } else {
                s.isco_codes.iter().any(|c| c.to_lowercase().contains(&occ))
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
    Ok(Json(serde_json::json!({
        "tenant_id": caller_tenant,
        "caller_role": format!("{:?}", caller_role),
        "pii_protection_mode": role_pii_mode_str(caller_role),
        "pii_summaries": pii_summaries,
        "staff": masked_list
    })))
}

async fn get_staff_detail_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(staff_id): Path<String>,
    Query(q): Query<TenantFilterQuery>,
) -> Result<Response, AuthError> {
    let principal = state.authenticate(&headers, q.tenant_id.as_deref())?;
    let caller_tenant = principal.tenant_id;
    let caller_role = principal.role;
    let staff_guard = state.staff.read().expect("staff lock");
    let Some(found) = staff_guard
        .iter()
        .find(|s| s.staff_id == staff_id && s.tenant_id == caller_tenant)
        .cloned()
    else {
        return Ok((
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({ "error": "Staff profile not found in caller tenant" })),
        )
            .into_response());
    };
    drop(staff_guard);

    let pii_status = build_role_pii_summary(&found, caller_role);
    let projected = project_staff_for_role(&found, caller_role);
    Ok((
        StatusCode::OK,
        Json(serde_json::json!({
            "tenant_id": caller_tenant,
            "caller_role": format!("{:?}", caller_role),
            "pii_protection_mode": role_pii_mode_str(caller_role),
            "pii_status": pii_status,
            "staff": projected
        })),
    )
        .into_response())
}

#[derive(Debug, Deserialize)]
pub struct AddStaffEvidenceRequest {
    pub tenant_id: Option<String>,
    pub kind: String,
    pub source: Option<String>,
    pub verification: Option<String>,
    pub observed_on: Option<chrono::NaiveDate>,
    pub note: String,
    pub url: Option<String>,
    pub operator_id: Option<String>,
}

async fn add_staff_evidence_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(staff_id): Path<String>,
    Json(req): Json<AddStaffEvidenceRequest>,
) -> Result<Response, AuthError> {
    let principal = state.authenticate(&headers, req.tenant_id.as_deref())?;
    if !matches!(principal.role, AppRole::Operator | AppRole::BranchManager)
        || req
            .operator_id
            .as_ref()
            .is_some_and(|id| id != &principal.principal_id)
    {
        return Err(AuthError::InsufficientRole);
    }
    if req
        .verification
        .as_deref()
        .is_some_and(|status| status != "unverified")
    {
        return Ok((
            StatusCode::UNPROCESSABLE_ENTITY,
            Json(serde_json::json!({ "error": "EVIDENCE_VERIFICATION_NOT_SUPPORTED" })),
        )
            .into_response());
    }
    let kind = req.kind.trim();
    let note = req.note.trim();
    if kind.is_empty() || note.is_empty() {
        return Ok((
            StatusCode::UNPROCESSABLE_ENTITY,
            Json(serde_json::json!({ "error": "EVIDENCE_DETAILS_REQUIRED" })),
        )
            .into_response());
    }
    let caller_tenant = principal.tenant_id;
    let mut staff_guard = state.staff.write().expect("staff write lock");
    let Some(staff) = staff_guard
        .iter_mut()
        .find(|s| s.staff_id == staff_id && s.tenant_id == caller_tenant)
    else {
        return Ok((
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({ "error": "Staff profile not found in caller tenant" })),
        )
            .into_response());
    };

    let record = StaffEvidenceRecord {
        id: format!("ev-{}-{}", staff_id, staff.evidence_items.len() + 1),
        tenant_id: caller_tenant,
        staff_id: staff_id.clone(),
        kind: kind.to_string(),
        source: req
            .source
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("unspecified")
            .to_string(),
        verification: "unverified".into(),
        observed_on: req.observed_on.map(|date| date.to_string()),
        note: note.to_string(),
        url: req.url,
        recorded_by: principal.principal_id,
        created_at: chrono::Utc::now().to_rfc3339(),
    };
    staff.evidence_items.insert(0, record.clone());
    let items = staff.evidence_items.clone();
    drop(staff_guard);

    Ok((
        StatusCode::CREATED,
        Json(serde_json::json!({
            "staff_id": staff_id,
            "added": record,
            "evidence_items": items
        })),
    )
        .into_response())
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
) -> Result<Response, AuthError> {
    let principal = state.authenticate(&headers, None)?;
    let caller_tenant = principal.tenant_id;
    let operator_id = principal.principal_id;
    let role = principal.role;
    let caller_stamp = principal.stamp_id;

    let staff_guard = state.staff.read().expect("staff lock");
    let Some(target_staff) = staff_guard.iter().find(|s| s.staff_id == staff_id).cloned() else {
        return Ok((
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({ "error": "Staff profile not found" })),
        )
            .into_response());
    };
    drop(staff_guard);

    let tenants_guard = state.tenants.read().expect("tenants lock");
    let isolation_mode = tenants_guard
        .iter()
        .find(|t| t.tenant_id == target_staff.tenant_id)
        .map(|t| t.isolation_mode)
        .unwrap_or(IsolationMode::SharedPoolRls);
    drop(tenants_guard);

    let same_tenant = caller_tenant == target_staff.tenant_id;
    let same_stamp = target_staff.stamp_id.as_deref() == Some(caller_stamp.as_str());

    let has_jit = req
        .jit_ticket_id
        .as_ref()
        .map(|t| t.starts_with("JIT-") && t.len() >= 8)
        .unwrap_or(false);

    let velocity_cap = state.velocity_limiter.velocity_cap();

    let ctx = AccessContext {
        caller_tenant: u32::from(same_tenant),
        target_tenant: 1,
        isolation_mode,
        caller_stamp: u32::from(same_stamp),
        target_stamp: 1,
        role,
        pii_class: req.pii_class,
        has_jit_ticket: has_jit,
        reveals_in_15m: 0,
        velocity_cap,
    };

    let (decision, new_count) =
        state
            .velocity_limiter
            .evaluate_reveal(&caller_tenant, &operator_id, ctx);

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
        return Ok((
            status,
            Json(serde_json::json!({
                "decision": decision.to_lean_str(),
                "staff_id": staff_id,
                "pii_class": req.pii_class,
                "remaining_velocity_budget_15m": velocity_cap.saturating_sub(new_count),
                "audit_chain_hash": audit_entry.current_hash,
                "audit_seq": audit_entry.seq,
                "sentinel_alert_emitted": false,
            })),
        )
            .into_response());
    }

    let revealed_payload = match req.pii_class {
        PiiClass::ClassB => serde_json::to_value(&target_staff.unmasked_pii_class_b)
            .unwrap_or(serde_json::json!(null)),
        PiiClass::ClassA => serde_json::to_value(&target_staff.unmasked_pii_class_a)
            .unwrap_or(serde_json::json!(null)),
        PiiClass::ClassC => serde_json::json!({ "skill_summary": target_staff.skill_summary }),
    };

    Ok((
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
        .into_response())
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
) -> Result<Json<serde_json::Value>, AuthError> {
    let principal = state.authenticate(&headers, q.tenant_id.as_deref())?;
    let caller_tenant = principal.tenant_id;
    let kw = q.q.as_deref().unwrap_or("").trim().to_lowercase();
    let occ = q.occupation.as_deref().unwrap_or("").trim().to_lowercase();
    let biz = q
        .business_type
        .as_deref()
        .unwrap_or("")
        .trim()
        .to_lowercase();
    let status_filter = q.status.as_deref().unwrap_or("").trim().to_lowercase();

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

    Ok(Json(serde_json::json!({
        "tenant_id": caller_tenant,
        "total_matching": filtered.len(),
        "available_occupations": occupations,
        "jobs": filtered
    })))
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
) -> Result<Response, AuthError> {
    let started = std::time::Instant::now();
    let principal = state.authenticate(&headers, q.tenant_id.as_deref())?;
    let caller_tenant = principal.tenant_id;
    let caller_role = principal.role;
    let operator_id = q.operator_id.unwrap_or(principal.principal_id);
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
        return Ok((
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({ "error": "Job requisition not found in caller tenant" })),
        )
            .into_response());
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
    let (op_weights, feedback_hist) = state.demo_feedback_snapshot(&caller_tenant, &operator_id);
    let enabled_plugins = {
        let t_guard = state.tenants.read().expect("tenants lock");
        t_guard
            .iter()
            .find(|t| t.tenant_id == caller_tenant)
            .map(|t| t.enabled_plugins.clone())
            .unwrap_or_default()
    };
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
                .take(max_return.min(5))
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

    Ok((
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
                "eligible_edges_before_pruning": global_mcmf.eligible_edges_before_pruning,
                "optimality_scope": global_mcmf.optimality_scope,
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
        .into_response())
}

async fn get_job_candidates_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(job_id): Path<String>,
    Query(q): Query<JobCandidatesQuery>,
) -> Result<Response, AuthError> {
    get_job_detail_handler(State(state), headers, Path(job_id), Query(q)).await
}

async fn list_operators_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<TenantFilterQuery>,
) -> Result<Json<serde_json::Value>, AuthError> {
    let principal = state.authenticate(&headers, q.tenant_id.as_deref())?;
    let ops = state.operator_weights.read().expect("ops lock");
    let list: Vec<_> = ops
        .values()
        .filter(|op| op.tenant_id == principal.tenant_id)
        .collect();
    Ok(Json(serde_json::json!({
        "tenant_id": principal.tenant_id,
        "total_operators": list.len(),
        "operators_per_tenant": list.len(),
        "operators": list
    })))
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
) -> Result<Json<serde_json::Value>, AuthError> {
    let principal = state.authenticate(&headers, req.tenant_id.as_deref())?;
    let caller_tenant = principal.tenant_id;
    let operator_id = req.operator_id.unwrap_or(principal.principal_id);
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

    let (op_weights, feedback_hist) = state.demo_feedback_snapshot(&caller_tenant, &operator_id);

    let enabled_plugins = {
        let t_guard = state.tenants.read().expect("tenants lock");
        t_guard
            .iter()
            .find(|t| t.tenant_id == caller_tenant)
            .map(|t| t.enabled_plugins.clone())
            .unwrap_or_default()
    };

    let proposals = rank_demo_proposals(
        &caller_tenant,
        &staff_pool,
        &filtered_jobs,
        DemoOperatorScoring {
            weights: &op_weights,
            feedback_history: &feedback_hist,
        },
        &enabled_plugins,
        &state.wasm_sandbox,
        top_k,
    );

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

    Ok(Json(serde_json::json!({
        "tenant_id": caller_tenant,
        "operator_id": operator_id,
        "operator_weights": op_weights,
        "enabled_plugins": enabled_plugins,
        "selected_job_id": target_job.map(|j| j.job_id.clone()),
        "proposals_count": proposals.len(),
        "proposals": proposals,
        "job_candidates": job_candidates,
    })))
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
) -> Result<Json<serde_json::Value>, AuthError> {
    let principal = state.authenticate(&headers, q.tenant_id.as_deref())?;
    let caller_tenant = principal.tenant_id;
    let guard = state.feedback_history.read().expect("feedback lock");
    let items: Vec<OperatorFeedbackEntry> = guard
        .iter()
        .filter(|f| f.tenant_id == caller_tenant)
        .filter(|f| {
            q.job_id
                .as_ref()
                .map(|jid| &f.job_id == jid)
                .unwrap_or(true)
        })
        .filter(|f| {
            q.staff_id
                .as_ref()
                .map(|sid| &f.staff_id == sid)
                .unwrap_or(true)
        })
        .cloned()
        .collect();
    Ok(Json(serde_json::json!({
        "tenant_id": caller_tenant,
        "feedback_history": items
    })))
}

fn default_feedback_reason_code() -> FeedbackReasonCode {
    FeedbackReasonCode::NaturalLanguageAuto
}

#[derive(Debug, Deserialize)]
pub struct SubmitFeedbackRequest {
    pub tenant_id: Option<String>,
    pub operator_id: Option<String>,
    pub proposal_id: String,
    pub job_id: Option<String>,
    pub staff_id: Option<String>,
    pub verdict: FeedbackVerdict,
    #[serde(default = "default_feedback_reason_code")]
    pub reason_code: FeedbackReasonCode,
    pub note: Option<String>,
}

async fn submit_feedback_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<SubmitFeedbackRequest>,
) -> Result<Json<serde_json::Value>, Response> {
    let principal = state
        .authenticate(&headers, req.tenant_id.as_deref())
        .map_err(IntoResponse::into_response)?;
    let caller_tenant = principal.tenant_id;
    let operator_id = principal.principal_id;
    if !matches!(principal.role, AppRole::Operator | AppRole::BranchManager)
        || req
            .operator_id
            .as_ref()
            .is_some_and(|id| id != &operator_id)
    {
        return Err(AuthError::InsufficientRole.into_response());
    }

    let not_found = || {
        (
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({"error": "MATCH_PROPOSAL_NOT_FOUND"})),
        )
            .into_response()
    };

    let jobs_guard = state.jobs.read().expect("jobs lock");
    let staff_guard = state.staff.read().expect("staff lock");
    let proposal = req
        .proposal_id
        .strip_prefix("prop-")
        .ok_or_else(not_found)?;
    let mut resolved = jobs_guard
        .iter()
        .filter(|job| {
            job.tenant_id == caller_tenant && req.job_id.as_ref().is_none_or(|id| id == &job.job_id)
        })
        .filter_map(|job| {
            proposal
                .strip_prefix(&job.job_code)
                .and_then(|suffix| suffix.strip_prefix('-'))
                .map(|staff_code| (job, staff_code))
        })
        .flat_map(|(job, staff_code)| {
            staff_guard
                .iter()
                .filter(move |staff| {
                    staff.tenant_id == job.tenant_id && staff.staff_code == staff_code
                })
                .map(move |staff| (job, staff))
        })
        .filter(|(_, staff)| req.staff_id.as_ref().is_none_or(|id| id == &staff.staff_id));
    let (job, staff) = resolved.next().ok_or_else(not_found)?;
    if resolved.next().is_some() || !is_candidate_eligible(staff, job) {
        return Err(not_found());
    }

    let job_id = job.job_id.clone();
    let staff_id = staff.staff_id.clone();
    let actual_breakdown = evaluate_candidate_features(staff, job);
    drop(jobs_guard);
    drop(staff_guard);

    let raw_note = req.note.as_deref().unwrap_or("");
    let mut guard = state.operator_weights.write().expect("op write lock");
    let entry = guard
        .get_mut(&operator_id)
        .filter(|op| op.tenant_id == caller_tenant)
        .ok_or_else(|| AuthError::InsufficientRole.into_response())?;

    let update_res: FeedbackUpdateResult = apply_operator_feedback_with_note(
        entry,
        req.verdict,
        req.reason_code,
        raw_note,
        180,
        &actual_breakdown,
    );
    let updated_op = entry.clone();

    let resolved_reason_str = serde_json::to_value(update_res.resolved_reason_code)
        .ok()
        .and_then(|v| v.as_str().map(String::from))
        .unwrap_or_else(|| "NATURAL_LANGUAGE_AUTO".to_string());
    let verdict_str = serde_json::to_value(req.verdict)
        .ok()
        .and_then(|v| v.as_str().map(String::from))
        .unwrap_or_else(|| format!("{:?}", req.verdict).to_uppercase());

    let mut fb_guard = state.feedback_history.write().expect("feedback write lock");
    let fb_entry = OperatorFeedbackEntry {
        id: format!("fb-{}", fb_guard.len() + 1),
        tenant_id: caller_tenant,
        job_id,
        staff_id,
        operator_id: operator_id.clone(),
        operator_name: updated_op.operator_name.clone(),
        verdict: verdict_str,
        reason_code: resolved_reason_str.clone(),
        note: update_res.sanitized_note.clone(),
        extracted_axes: update_res.extracted_axes.clone(),
        extracted_tags: update_res.extracted_tags.clone(),
        created_at: chrono::Utc::now().to_rfc3339(),
    };
    fb_guard.insert(0, fb_entry.clone());
    drop(fb_guard);

    Ok(Json(serde_json::json!({
        "proposal_id": req.proposal_id,
        "operator_id": operator_id,
        "verdict": req.verdict,
        "reason_code": resolved_reason_str,
        "note": update_res.sanitized_note,
        "feedback_entry": fb_entry,
        "learning_result": update_res,
        "operator_weights": updated_op,
    })))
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
) -> Result<Json<serde_json::Value>, AuthError> {
    let principal = state.authenticate(&headers, q.tenant_id.as_deref())?;
    let caller_tenant = principal.tenant_id;
    let guard = state.introductions.read().expect("intro lock");
    let items: Vec<IntroductionRecord> = guard
        .iter()
        .filter(|i| i.tenant_id == caller_tenant)
        .filter(|i| {
            q.job_id
                .as_ref()
                .map(|jid| &i.job_id == jid)
                .unwrap_or(true)
        })
        .filter(|i| {
            q.staff_id
                .as_ref()
                .map(|sid| &i.staff_id == sid)
                .unwrap_or(true)
        })
        .cloned()
        .collect();
    Ok(Json(serde_json::json!({
        "tenant_id": caller_tenant,
        "introductions": items
    })))
}

async fn create_introduction_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<CreateIntroductionRequest>,
) -> Result<Response, AuthError> {
    let principal = state.authenticate(&headers, req.tenant_id.as_deref())?;
    let caller_tenant = principal.tenant_id;
    let jobs_guard = state.jobs.read().expect("jobs lock");
    let Some(job) = jobs_guard
        .iter()
        .find(|j| j.job_id == req.job_id && j.tenant_id == caller_tenant)
    else {
        return Ok((
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({ "error": "Job requisition not found in caller tenant" })),
        )
            .into_response());
    };
    let staff_guard = state.staff.read().expect("staff lock");
    let Some(staff) = staff_guard
        .iter()
        .find(|s| s.staff_id == req.staff_id && s.tenant_id == caller_tenant)
    else {
        return Ok((
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({ "error": "Staff profile not found in caller tenant" })),
        )
            .into_response());
    };
    let mut intro_guard = state.introductions.write().expect("intro write lock");
    if let Some(existing) = intro_guard
        .iter()
        .find(|i| {
            i.tenant_id == caller_tenant && i.job_id == req.job_id && i.staff_id == req.staff_id
        })
        .cloned()
    {
        return Ok((
            StatusCode::OK,
            Json(serde_json::json!({
                "created": false,
                "introduction": existing
            })),
        )
            .into_response());
    }

    if !is_candidate_eligible(staff, job) {
        return Ok(introduction_ineligible());
    }

    let rec = IntroductionRecord {
        intro_id: format!("intro-{}", 5001 + intro_guard.len()),
        tenant_id: caller_tenant,
        job_id: req.job_id,
        job_code: job.job_code.clone(),
        job_title: job.title.clone(),
        client_name: job.client_name.clone(),
        business_type: if job.business_type.is_empty() {
            "dispatch".into()
        } else {
            job.business_type.clone()
        },
        staff_id: req.staff_id,
        staff_code: staff.staff_code.clone(),
        staff_masked_name: staff.masked_display_name.clone(),
        status: "shortlisted".into(),
        candidate_consent: false,
        proposed_slots: Vec::new(),
        confirmed_slot: None,
        agreed_hourly_pay_yen: Some(job.hourly_pay_yen),
        agreed_start_date: Some("2026-05-01".into()),
        note: req
            .note
            .unwrap_or_else(|| "案件詳細・候補者比較から紹介・配置候補に追加".into()),
        updated_at: "2026-04-15T13:00:00Z".into(),
    };
    intro_guard.insert(0, rec.clone());
    drop(intro_guard);

    Ok((
        StatusCode::CREATED,
        Json(serde_json::json!({
            "created": true,
            "introduction": rec
        })),
    )
        .into_response())
}

fn introduction_ineligible() -> Response {
    (
        StatusCode::UNPROCESSABLE_ENTITY,
        Json(serde_json::json!({
            "error": "INTRODUCTION_PAIR_INELIGIBLE",
            "message": "現在の求人・候補者・時給の派遣条件を確認できないか、条件を満たしていません。"
        })),
    )
        .into_response()
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
enum IntroductionAction {
    RequestConsent,
    RecordConsent,
    ProposeInterview,
    #[serde(alias = "confirm_assignment")]
    ConfirmPlacement,
    Cancel,
}

#[derive(Debug, Deserialize)]
struct AdvanceIntroductionRequest {
    action: IntroductionAction,
    proposed_slots: Option<Vec<String>>,
    confirmed_slot: Option<String>,
    agreed_hourly_pay_yen: Option<i32>,
    agreed_start_date: Option<String>,
    note: Option<String>,
}

async fn advance_introduction_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Path(intro_id): Path<String>,
    Json(req): Json<AdvanceIntroductionRequest>,
) -> Result<Response, AuthError> {
    let principal = state.authenticate(&headers, None)?;
    let caller_tenant = principal.tenant_id;
    // Keep the job and staff data stable until the introduction update is complete.
    let jobs_guard = state.jobs.read().expect("jobs lock");
    let staff_guard = state.staff.read().expect("staff lock");
    let mut intro_guard = state.introductions.write().expect("intro write lock");
    let Some(intro) = intro_guard
        .iter_mut()
        .find(|i| i.intro_id == intro_id && i.tenant_id == caller_tenant)
    else {
        return Ok((
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({ "error": "Introduction record not found" })),
        )
            .into_response());
    };

    if matches!(req.action, IntroductionAction::ProposeInterview)
        && intro.business_type != "placement"
    {
        return Ok((
            StatusCode::BAD_REQUEST,
            Json(serde_json::json!({
                "error": "PRIOR_INTERVIEW_REQUIRES_PLACEMENT",
                "message": "通常派遣では派遣先による事前面接・選考は設定できません。このデモで面談日程を記録できるのは紹介予定派遣のみです。"
            })),
        )
            .into_response());
    }

    let allowed = match req.action {
        IntroductionAction::RequestConsent => intro.status == "shortlisted",
        IntroductionAction::RecordConsent => intro.status == "requested",
        IntroductionAction::ProposeInterview => {
            intro.status == "consented" && intro.candidate_consent
        }
        IntroductionAction::ConfirmPlacement => {
            matches!(intro.status.as_str(), "consented" | "interview_scheduled")
                && intro.candidate_consent
        }
        IntroductionAction::Cancel => matches!(
            intro.status.as_str(),
            "shortlisted" | "requested" | "consented" | "interview_scheduled"
        ),
    };
    if !allowed {
        return Ok((
            StatusCode::CONFLICT,
            Json(serde_json::json!({
                "error": "INTRODUCTION_TRANSITION_CONFLICT",
                "message": "現在の紹介ステータスまたは同意の記録では、この操作はできません。"
            })),
        )
            .into_response());
    }

    if !matches!(req.action, IntroductionAction::Cancel) {
        let job = jobs_guard
            .iter()
            .find(|job| job.tenant_id == caller_tenant && job.job_id == intro.job_id);
        let staff = staff_guard
            .iter()
            .find(|staff| staff.tenant_id == caller_tenant && staff.staff_id == intro.staff_id);
        let Some((job, staff)) = job.zip(staff) else {
            return Ok(introduction_ineligible());
        };
        if !is_candidate_eligible(staff, job)
            || (matches!(req.action, IntroductionAction::ProposeInterview)
                && job.business_type != "placement")
        {
            return Ok(introduction_ineligible());
        }
        if matches!(req.action, IntroductionAction::ConfirmPlacement) {
            let wage = req
                .agreed_hourly_pay_yen
                .or(intro.agreed_hourly_pay_yen)
                .unwrap_or(job.hourly_pay_yen);
            if !meets_job_minimum_wage(job, wage) {
                return Ok(introduction_ineligible());
            }
            intro.agreed_hourly_pay_yen = Some(wage);
        }
    }

    match req.action {
        IntroductionAction::RequestConsent => {
            intro.status = "requested".into();
            intro.note = req
                .note
                .unwrap_or_else(|| "本人同意の依頼を記録（デモ・通知なし）".into());
        }
        IntroductionAction::RecordConsent => {
            intro.status = "consented".into();
            intro.candidate_consent = true;
            intro.note = req
                .note
                .unwrap_or_else(|| "オペレーターが本人同意を記録（デモ）".into());
        }
        IntroductionAction::ProposeInterview => {
            intro.status = "interview_scheduled".into();
            intro.proposed_slots = req.proposed_slots.unwrap_or_else(|| {
                vec![
                    "2026-04-25 14:00–15:00（オンライン選考）".into(),
                    "2026-04-28 11:00–12:00（現地オフィス）".into(),
                ]
            });
            intro.confirmed_slot = req
                .confirmed_slot
                .or_else(|| intro.proposed_slots.first().cloned());
            intro.note = req
                .note
                .unwrap_or_else(|| "紹介予定派遣の面談日程を記録（デモ・通知なし）".into());
        }
        IntroductionAction::ConfirmPlacement => {
            intro.status = "placed".into();
            if let Some(dt) = req.agreed_start_date {
                intro.agreed_start_date = Some(dt);
            }
            intro.note = req
                .note
                .unwrap_or_else(|| "就業決定を記録（デモ・明示書発行なし）".into());
        }
        IntroductionAction::Cancel => {
            intro.status = "cancelled".into();
            intro.note = req
                .note
                .unwrap_or_else(|| "辞退または見送りによりクローズ".into());
        }
    }
    intro.updated_at = "2026-04-15T13:30:00Z".into();
    let updated = intro.clone();
    drop(intro_guard);

    Ok((
        StatusCode::OK,
        Json(serde_json::json!({
            "introduction": updated
        })),
    )
        .into_response())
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

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
enum CopilotExampleMode {
    QueryParse,
    ProposalExplain,
    ScoutDraft,
    OnboardingGuide,
}

#[derive(Debug, Deserialize)]
struct CopilotAssistRequest {
    mode: CopilotExampleMode,
}

async fn copilot_assist_handler(Json(req): Json<CopilotAssistRequest>) -> Json<serde_json::Value> {
    let (title, reply_markdown, structured_filters, compliance_considerations) = match req.mode {
        CopilotExampleMode::QueryParse => (
            "自然言語から検索条件への変換例",
            "架空の依頼：「東京駅まで片道40分以内、残業月30時間以内、RustとAzure設計経験のある候補者」。下記の条件はこの依頼に対応する固定例です。",
            serde_json::json!({
                "isco_codes": ["ISCO-2512", "ISCO-2522"],
                "max_commute_minutes": 40,
                "required_credentials": ["Azure Solutions Architect Expert", "Rust"],
                "example_monthly_overtime_limit_hours": 30
            }),
            vec![
                "派遣禁止業務の該当性は実際の業務内容で確認",
                "残業条件は適用される36協定と照合",
            ],
        ),
        CopilotExampleMode::ProposalExplain => (
            "マッチング提案の説明例",
            "架空の提案では、スキル類似度92%、資格・過去の就業実績95%、通勤利便性85%を説明に使います。表示中の候補者の実測値ではありません。",
            serde_json::json!({
                "top_candidate": "DEMO-CANDIDATE-A",
                "final_score": 0.948,
                "wasm_plugin_delta": 0.095
            }),
            vec![
                "抵触日は対象の事業所・組織単位・派遣契約に基づいて確認",
                "スコアだけで派遣可否や採否を決定しない",
            ],
        ),
        CopilotExampleMode::ScoutDraft => (
            "スカウト連絡文の例",
            "【架空の文面】候補者A 様\nRustを使う開発案件（例：時給3,350円）をご案内します。関心がございましたら、業務内容と就業条件をご確認ください。",
            serde_json::json!({
                "document_type": "scout_message",
                "hourly_pay_yen": 3350
            }),
            vec![
                "文面例は正式な就業条件明示書ではない",
                "送付前に対象案件の実際の就業条件を確認",
            ],
        ),
        CopilotExampleMode::OnboardingGuide => (
            "オペレーター画面の案内例",
            "求人一覧から案件を選び、候補者カードを開くと詳細を確認できます。所見は、対象の案件と候補者を確認してから登録します。",
            serde_json::json!({ "example_steps": ["案件を選択", "候補者詳細を確認", "所見を登録"] }),
            vec!["候補者の詳細や連絡先は担当業務に必要な範囲で参照"],
        ),
    };

    Json(serde_json::json!({
        "mode": req.mode,
        "assist_source": "demo_fixture",
        "llm_called": false,
        "title": title,
        "reply_markdown": reply_markdown,
        "structured_filters": structured_filters,
        "compliance_considerations": compliance_considerations,
        "pii_scrubbed_before_llm": null
    }))
}

#[derive(Debug, Deserialize)]
pub struct FabricNlQueryRequest {
    pub tenant_id: Option<String>,
}

async fn fabric_nl_analytics_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<FabricNlQueryRequest>,
) -> Result<Json<serde_json::Value>, AuthError> {
    let principal = state.authenticate(&headers, req.tenant_id.as_deref())?;
    let caller_tenant = principal.tenant_id;
    Ok(Json(serde_json::json!({
        "tenant_id": caller_tenant,
        "analysis_source": "demo_fixture",
        "semantic_model": "StaffMatching_HorizonDB_DirectLake_IQ",
        "headline_conclusion": "架空の分析例（同じ支店内）：オペレータA（佐藤）の6ヶ月定着率は 94.2%、オペレータB（鈴木）は 78.4%（差 +15.8pt、例示 p = 0.0038）です。",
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
        "executed_dax_query": null,
        "example_dax_query": "EVALUATE SUMMARIZECOLUMNS('DimOperator'[tenant_id], 'DimOperator'[branch_id], 'DimOperator'[operator_id], \"Retention6M\", [Retention Rate 6M %], \"AvgCommuteMin\", [Avg Commute Minutes], \"OvertimeLoadPct\", [36 Agreement Utilization %])",
        "privacy_governance": {
            "fabric_rls_applied": null,
            "ols_hidden_columns": null,
            "min_cohort_size_in_result": null,
            "lean4_invariant_enforced": null
        }
    })))
}

async fn audit_chain_handler(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Result<Json<serde_json::Value>, AuthError> {
    let principal = state.authenticate(&headers, None)?;
    let (records, verified) = state.audit_ledger.tenant_snapshot(&principal.tenant_id);
    Ok(Json(serde_json::json!({
        "verified": verified,
        "total_records": records.len(),
        "records": records
    })))
}

#[cfg(test)]
#[cfg_attr(coverage_nightly, coverage(off))]
mod demo_api_tests;

#[cfg(test)]
#[cfg_attr(coverage_nightly, coverage(off))]
mod tests {
    use super::*;
    use axum::{
        body::{to_bytes, Body},
        http::Request,
    };
    use tower::ServiceExt;

    const FIXTURE_TENANT: &str = "11111111-1111-1111-1111-111111111111";
    const FIXTURE_OPERATOR: &str = "00000000-0000-0000-0000-000000000099";
    const FIXTURE_OVERSIZED_OPERATOR: &str = "00000000-0000-0000-0000-000000000094";
    const FIXTURE_SIGNING_SECRET: &str = "test-only-principal-signing-secret-1234";

    fn production_fixture_repo(url_env: &str) -> HorizonDbRepository {
        let url = std::env::var(url_env)
            .unwrap_or_else(|_| panic!("TLS fixture connection string required in {url_env}"));
        HorizonDbRepository::with_connection_config(Some(url), "require")
    }

    fn production_fixture_app(url_env: &str) -> Router {
        build_app(
            AppState::new_production(production_fixture_repo(url_env), FIXTURE_SIGNING_SECRET)
                .unwrap(),
        )
    }

    fn production_fixture_token(user_id: &str) -> String {
        auth::issue_signed_principal_token(
            FIXTURE_SIGNING_SECRET,
            user_id,
            FIXTURE_TENANT,
            "shared",
            AppRole::Operator,
            u64::MAX / 2,
        )
    }

    fn production_fixture_allocation(user_id: &str) -> Request<Body> {
        let token = production_fixture_token(user_id);
        Request::post("/api/v1/matching/global-mcmf")
            .header("authorization", format!("Bearer {token}"))
            .header("content-type", "application/json")
            .body(Body::from("{}"))
            .unwrap()
    }

    #[tokio::test]
    #[ignore = "requires db/tests/production_api_fixture.sql and a TLS connection"]
    async fn production_reads_and_allocates_via_tls_and_rls() {
        const ALLOWED_JOB: &str = "cccccccc-0001-0001-0001-000000000001";
        const ALLOWED_STAFF: &str = "aaaaaaaa-0001-0001-0001-000000000001";
        const PROHIBITED_JOB: &str = "cccccccc-0001-0001-0001-000000000003";
        let app = production_fixture_app("STAFFMATCH_TEST_DB_URL");
        let token = production_fixture_token(FIXTURE_OPERATOR);
        let send = |uri: &str, body: Option<&str>| {
            let request = Request::builder()
                .uri(uri)
                .header("Authorization", format!("Bearer {token}"));
            let request = if let Some(body) = body {
                request
                    .method("POST")
                    .header("Content-Type", "application/json")
                    .body(Body::from(body.to_owned()))
            } else {
                request.body(Body::empty())
            }
            .unwrap();
            app.clone().oneshot(request)
        };
        let ready = send("/api/v1/readyz", None).await.unwrap();
        let status = ready.status();
        let body = to_bytes(ready.into_body(), 65536).await.unwrap();
        assert_eq!(status, StatusCode::OK, "{}", String::from_utf8_lossy(&body));
        let ready: RepositoryReadiness = serde_json::from_slice(&body).unwrap();
        assert_eq!(ready.execution_mode, ExecutionMode::Production);
        assert!(ready.ready && ready.db_connected && ready.schemas_verified);
        assert!(!ready.demo_fallback_active);

        let fixture_job = format!("/api/v1/jobs/{ALLOWED_JOB}?tenant_id={FIXTURE_TENANT}");
        let unauthenticated = app
            .clone()
            .oneshot(
                Request::get(fixture_job.as_str())
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(unauthenticated.status(), StatusCode::UNAUTHORIZED);
        let allowed = send(&fixture_job, None).await.unwrap();
        assert_eq!(allowed.status(), StatusCode::OK);
        let body = to_bytes(allowed.into_body(), 65536).await.unwrap();
        let allowed: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(allowed["job"]["tenant_id"], FIXTURE_TENANT);
        assert_eq!(allowed["job"]["job_id"], ALLOWED_JOB);
        let denied = send("/api/v1/jobs/cccccccc-0001-0001-0001-000000000002", None)
            .await
            .unwrap();
        assert_eq!(denied.status(), StatusCode::NOT_FOUND);
        let unassigned_actor = production_fixture_token("00000000-0000-0000-0000-000000000098");
        let denied = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/jobs")
                    .header("Authorization", format!("Bearer {unassigned_actor}"))
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(denied.status(), StatusCode::FORBIDDEN);
        let matched = send("/api/v1/matching/global-mcmf", Some("{}"))
            .await
            .unwrap();
        let status = matched.status();
        let body = to_bytes(matched.into_body(), 65536).await.unwrap();
        assert_eq!(status, StatusCode::OK, "{}", String::from_utf8_lossy(&body));
        let result: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(result["result"]["total_jobs"], 2);
        assert_eq!(result["result"]["feasible_edges"], 1);
        let assignments = result["result"]["assignments"].as_array().unwrap();
        assert_eq!(assignments.len(), 1);
        assert_eq!(assignments[0]["job_id"], ALLOWED_JOB);

        let delta = send(
            "/api/v1/matching/global-mcmf",
            Some(&format!(
                r#"{{"tenant_id":"{FIXTURE_TENANT}","delta_job_id":"{ALLOWED_JOB}"}}"#
            )),
        )
        .await
        .unwrap();
        let status = delta.status();
        let body = to_bytes(delta.into_body(), 65536).await.unwrap();
        assert_eq!(status, StatusCode::OK, "{}", String::from_utf8_lossy(&body));
        let delta: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(delta["tenant_id"], FIXTURE_TENANT);
        assert_eq!(delta["result"]["tenant_id"], FIXTURE_TENANT);
        assert_eq!(
            delta["result"]["optimality_scope"],
            "all_eligible_candidates"
        );
        assert_eq!(
            delta["result"]["assignments"].as_array().unwrap(),
            assignments
        );
        assert_eq!(delta["result"]["assignments"][0]["staff_id"], ALLOWED_STAFF);

        let delta = send(
            "/api/v1/matching/global-mcmf",
            Some(&format!(r#"{{"delta_job_id":"{PROHIBITED_JOB}"}}"#)),
        )
        .await
        .unwrap();
        assert_eq!(delta.status(), StatusCode::OK);
        let body = to_bytes(delta.into_body(), 65536).await.unwrap();
        let delta: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(delta["result"]["solved_components"], 0);
        assert_eq!(delta["result"]["assignments"], serde_json::json!([]));
    }

    #[tokio::test]
    #[ignore = "requires the generated Lean oracle and disposable production TLS fixture"]
    async fn lean4_production_membership_matches_tls_router() {
        #[derive(Debug, Deserialize)]
        struct Case {
            tenant: u8,
            actor: u8,
            role: String,
            shared_stamp: bool,
            allowed: bool,
            allocation_allowed: bool,
            visible_branches: Vec<u8>,
        }

        fn id(kind: u8, number: u8) -> String {
            format!("fa00000{kind}-0000-0000-0000-{number:012}")
        }

        let oracle = std::env::var_os("STAFFMATCH_RUNTIME_MEMBERSHIP_ORACLE_PATH")
            .expect("set STAFFMATCH_RUNTIME_MEMBERSHIP_ORACLE_PATH to the generated Lean oracle");
        let cases: Vec<Case> = serde_json::from_slice(&std::fs::read(oracle).unwrap()).unwrap();
        let app = production_fixture_app("STAFFMATCH_TEST_DB_URL");
        let mut seen = std::collections::HashSet::new();
        for case in cases {
            let role = AppRole::from_lean_str(&case.role).unwrap();
            assert!(seen.insert((
                case.tenant,
                case.actor,
                case.role.clone(),
                case.shared_stamp
            )));
            let tenant = id(0, case.tenant);
            let token = auth::issue_signed_principal_token(
                FIXTURE_SIGNING_SECRET,
                &id(1, case.actor),
                &tenant,
                if case.shared_stamp {
                    "shared"
                } else {
                    "dedicated"
                },
                role,
                u64::MAX / 2,
            );
            let send = |uri: String, post: Option<serde_json::Value>| {
                let mut request = Request::builder()
                    .uri(uri)
                    .header("authorization", format!("Bearer {token}"));
                let body = if let Some(post) = post {
                    request = request
                        .method("POST")
                        .header("content-type", "application/json");
                    Body::from(post.to_string())
                } else {
                    Body::empty()
                };
                app.clone().oneshot(request.body(body).unwrap())
            };
            let list_status = if case.allowed {
                StatusCode::OK
            } else {
                StatusCode::FORBIDDEN
            };
            let expected: Vec<_> = case
                .visible_branches
                .iter()
                .map(|&branch| (id(2, branch), id(3, branch)))
                .collect();
            for (path, list, detail, field) in [
                ("jobs", "jobs", "job", "job_id"),
                ("staff", "staff", "staff", "staff_id"),
            ] {
                let route = format!("/api/v1/{path}");
                let response = send(route.clone(), None).await.unwrap();
                assert_eq!(response.status(), list_status, "{route}: {case:?}");
                if !case.allowed {
                    continue;
                }
                let bytes = to_bytes(response.into_body(), 16 * 1024).await.unwrap();
                let body: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
                let rows: Vec<_> = body[list]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|row| {
                        assert_eq!(row["tenant_id"], tenant, "{route}: {case:?}");
                        (
                            row[field].as_str().unwrap().to_owned(),
                            row["branch_id"].as_str().unwrap().to_owned(),
                        )
                    })
                    .collect();
                assert_eq!(rows, expected, "{route}: {case:?}");
                for branch in 1..=2 {
                    let resource = id(2, branch);
                    let allowed = case.visible_branches.contains(&branch);
                    let response = send(format!("{route}/{resource}"), None).await.unwrap();
                    assert_eq!(
                        response.status(),
                        if allowed {
                            StatusCode::OK
                        } else {
                            StatusCode::NOT_FOUND
                        },
                        "{route}/{resource}: {case:?}"
                    );
                    if allowed {
                        let bytes = to_bytes(response.into_body(), 16 * 1024).await.unwrap();
                        let body: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
                        assert_eq!(body[detail]["tenant_id"], tenant);
                        assert_eq!(body[detail]["branch_id"], id(3, branch));
                        assert_eq!(body[detail][field], resource);
                    }
                }
            }
            for branch in 1..=2 {
                let response = send(
                    "/api/v1/matching/global-mcmf".into(),
                    Some(serde_json::json!({"delta_job_id": id(2, branch)})),
                )
                .await
                .unwrap();
                let status = if !case.allocation_allowed {
                    StatusCode::FORBIDDEN
                } else if case.visible_branches.contains(&branch) {
                    StatusCode::OK
                } else {
                    StatusCode::NOT_FOUND
                };
                assert_eq!(
                    response.status(),
                    status,
                    "allocation branch {branch}: {case:?}"
                );
                if status == StatusCode::OK {
                    let bytes = to_bytes(response.into_body(), 16 * 1024).await.unwrap();
                    let body: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
                    assert_eq!(body["tenant_id"], tenant);
                    assert_eq!(body["result"]["total_jobs"], expected.len());
                }
            }
        }
        assert_eq!(seen.len(), 91);
    }

    #[tokio::test]
    #[ignore = "requires db/tests/production_api_fixture.sql and a TLS connection"]
    async fn production_checks_allocation_limits_across_assigned_branches() {
        let app = production_fixture_app("STAFFMATCH_TEST_DB_URL");
        for (actor, expected, scope) in [
            (
                "00000000-0000-0000-0000-000000000095",
                StatusCode::OK,
                "1000 orders and 25000 edges",
            ),
            (
                "00000000-0000-0000-0000-000000000096",
                StatusCode::UNPROCESSABLE_ENTITY,
                "25001 edges",
            ),
            (
                "00000000-0000-0000-0000-000000000097",
                StatusCode::UNPROCESSABLE_ENTITY,
                "1001 orders",
            ),
            (
                FIXTURE_OVERSIZED_OPERATOR,
                StatusCode::UNPROCESSABLE_ENTITY,
                "1000000 edges from 500 orders",
            ),
        ] {
            let response = app
                .clone()
                .oneshot(production_fixture_allocation(actor))
                .await
                .unwrap();
            let status = response.status();
            let body = to_bytes(response.into_body(), 64 * 1024).await.unwrap();
            let payload: serde_json::Value = serde_json::from_slice(&body).unwrap();
            assert_eq!(status, expected, "{scope}: {payload}");
            if expected == StatusCode::OK {
                let result = &payload["result"];
                assert_eq!(result["total_jobs"], 1000);
                assert_eq!(result["feasible_edges"], 25000);
                assert_eq!(result["optimality_scope"], "all_eligible_candidates");
                assert_eq!(result["assignments"].as_array().unwrap().len(), 50);
            } else {
                assert_eq!(
                    payload,
                    serde_json::json!({"error": "ALLOCATION_GRAPH_LIMIT_EXCEEDED"})
                );
            }
        }
    }

    #[tokio::test]
    #[ignore = "requires db/tests/g6_batch_fixture.sql and a disposable production TLS connection"]
    async fn production_solves_the_whole_g6_batch_fixture_via_tls() {
        let app = production_fixture_app("STAFFMATCH_TEST_DB_URL");
        let start = std::time::Instant::now();
        let response = app
            .oneshot(production_fixture_allocation(
                "00000000-0000-0000-0000-000000000092",
            ))
            .await
            .unwrap();
        let status = response.status();
        let body = to_bytes(response.into_body(), 1024 * 1024).await.unwrap();
        let elapsed = start.elapsed();
        assert_eq!(status, StatusCode::OK, "{}", String::from_utf8_lossy(&body));
        let payload: serde_json::Value = serde_json::from_slice(&body).unwrap();
        let result = &payload["result"];
        assert_eq!(result["total_jobs"], 500);
        assert_eq!(result["candidate_staff"], 10_000);
        assert_eq!(result["feasible_edges"], 20_000);
        assert_eq!(result["optimality_scope"], "all_eligible_candidates");
        assert_eq!(result["connected_components"], 1);
        assert_eq!(result["solved_components"], 1);
        assert_eq!(result["total_utility_score"], 494.25);

        let mut expected: std::collections::BTreeMap<_, _> = (1..=500)
            .map(|n| {
                (
                    format!("b6500000-0000-4000-8000-{n:012}"),
                    format!("b6600000-0000-4000-8000-{:012}", n * 100 + 1),
                )
            })
            .collect();
        for assignment in result["assignments"].as_array().unwrap() {
            let job = assignment["job_id"].as_str().unwrap();
            let staff = expected.remove(job).expect("one assignment per job");
            assert_eq!(
                assignment["staff_id"].as_str(),
                Some(staff.as_str()),
                "{job}"
            );
            assert_eq!(assignment["final_score"], 0.9885, "{job}");
        }
        assert!(expected.is_empty(), "not all 500 jobs were assigned");
        eprintln!("Synthetic batch through TLS (not G6 evidence): {elapsed:?}");
    }

    #[tokio::test]
    #[ignore = "requires the missing-grant role in db/tests/production_api_fixture.sql"]
    async fn production_readiness_rejects_missing_dispatch_grant() {
        let repo = production_fixture_repo("STAFFMATCH_TEST_DB_MISSING_GRANT_URL");
        let error = repo
            .probe_readiness(ExecutionMode::Production)
            .await
            .unwrap_err();
        assert_eq!(
            error,
            horizondb_repo::HorizonDbError::QueryFailed(
                "Missing production database dependencies or runtime grants: \
                 matching_core.staff_ai_staging, matching_core.valid_embedding_norm(double precision[])"
                    .into(),
            )
        );
        let app = build_app(AppState::new_production(repo, FIXTURE_SIGNING_SECRET).unwrap());
        let allocation = app
            .clone()
            .oneshot(production_fixture_allocation(FIXTURE_OPERATOR))
            .await
            .unwrap();
        assert_eq!(allocation.status(), StatusCode::SERVICE_UNAVAILABLE);

        let oversized = app
            .clone()
            .oneshot(production_fixture_allocation(FIXTURE_OVERSIZED_OPERATOR))
            .await
            .unwrap();
        assert_eq!(oversized.status(), StatusCode::UNPROCESSABLE_ENTITY);
        let body = to_bytes(oversized.into_body(), 65536).await.unwrap();
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&body).unwrap(),
            serde_json::json!({"error": "ALLOCATION_GRAPH_LIMIT_EXCEEDED"})
        );

        let readiness = app
            .oneshot(Request::get("/api/v1/readyz").body(Body::empty()).unwrap())
            .await
            .unwrap();
        let status = readiness.status();
        let body = to_bytes(readiness.into_body(), 65536).await.unwrap();
        assert_eq!(
            status,
            StatusCode::SERVICE_UNAVAILABLE,
            "{}",
            String::from_utf8_lossy(&body)
        );
    }

    async fn assert_production_role_rejected(url_env: &str, error: &str) {
        let repo = production_fixture_repo(url_env);
        assert_eq!(
            repo.probe_readiness(ExecutionMode::Production).await,
            Err(horizondb_repo::HorizonDbError::QueryFailed(error.into()))
        );

        let app = build_app(AppState::new_production(repo, FIXTURE_SIGNING_SECRET).unwrap());
        let token = production_fixture_token(FIXTURE_OPERATOR);
        for request in [
            Request::get("/api/v1/readyz").body(Body::empty()).unwrap(),
            Request::get("/api/v1/jobs")
                .header("authorization", format!("Bearer {token}"))
                .body(Body::empty())
                .unwrap(),
            production_fixture_allocation(FIXTURE_OPERATOR),
        ] {
            let path = request.uri().path().to_owned();
            let response = app.clone().oneshot(request).await.unwrap();
            assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE, "{path}");
        }
    }

    #[tokio::test]
    #[ignore = "requires the vault-grant role in db/tests/production_api_fixture.sql"]
    async fn production_rejects_vault_schema_usage() {
        assert_production_role_rejected(
            "STAFFMATCH_TEST_DB_VAULT_GRANT_URL",
            "Production runtime must not have access to the PII vault schema",
        )
        .await;
    }

    #[tokio::test]
    #[ignore = "requires the routing-grant role in db/tests/production_api_fixture.sql"]
    async fn production_rejects_tenant_routing_column_update() {
        assert_production_role_rejected(
            "STAFFMATCH_TEST_DB_ROUTING_GRANT_URL",
            "Production runtime must not own or have write privileges on tenant routing tables",
        )
        .await;
    }

    #[tokio::test]
    #[ignore = "requires the AI privilege fixture roles in db/tests/production_api_fixture.sql"]
    async fn production_rejects_ai_source_staging_and_approval_grants() {
        for (url_env, error) in [
            (
                "STAFFMATCH_TEST_DB_AI_SOURCE_GRANT_URL",
                "Production runtime must not own or have write privileges on AI sources or staging tables",
            ),
            (
                "STAFFMATCH_TEST_DB_AI_STAGING_GRANT_URL",
                "Production runtime must not own or have write privileges on AI sources or staging tables",
            ),
            (
                "STAFFMATCH_TEST_DB_AI_EXECUTE_GRANT_URL",
                "Production runtime must not have execute privileges on AI staging approval",
            ),
        ] {
            assert_production_role_rejected(url_env, error).await;
        }
    }

    #[tokio::test]
    #[ignore = "requires a restricted TLS fixture with migrations 001 through 010"]
    async fn pre_011_schema_is_unavailable() {
        let repo = production_fixture_repo("STAFFMATCH_TEST_DB_PRE_011_URL");
        assert!(matches!(
            repo.probe_readiness(ExecutionMode::Production).await,
            Err(horizondb_repo::HorizonDbError::QueryFailed(message))
                if message.contains("requires migration 011")
        ));
        let app = build_app(AppState::new_production(repo, FIXTURE_SIGNING_SECRET).unwrap());
        let token = production_fixture_token(FIXTURE_OPERATOR);
        for (path, expected) in [
            ("/api/v1/health", StatusCode::OK),
            ("/api/v1/readyz", StatusCode::SERVICE_UNAVAILABLE),
            ("/api/v1/jobs", StatusCode::SERVICE_UNAVAILABLE),
        ] {
            let response = app
                .clone()
                .oneshot(
                    Request::get(path)
                        .header("authorization", format!("Bearer {token}"))
                        .body(Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), expected, "{path}");
        }
        let allocation = app
            .oneshot(production_fixture_allocation(FIXTURE_OPERATOR))
            .await
            .unwrap();
        assert_eq!(allocation.status(), StatusCode::SERVICE_UNAVAILABLE);
        let body = to_bytes(allocation.into_body(), 4096).await.unwrap();
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&body).unwrap(),
            serde_json::json!({"error": "DATABASE_UNAVAILABLE"})
        );
    }

    #[test]
    fn allocation_uses_eligible_edges_and_the_same_graph_for_delta() {
        let data = demo::build_demo_dataset();
        let tenant = &data.jobs[0].tenant_id;
        let mut jobs: Vec<_> = (0..5)
            .map(|i| {
                let mut j = data.jobs[0].clone();
                j.job_id = format!("fixture-order-{i}");
                j.isco_code = format!("occ-{i}");
                j.headcount_limit = 1;
                j
            })
            .collect();
        let staff: Vec<_> = (0..5)
            .map(|i| {
                let mut s = data.staff[0].clone();
                s.staff_id = format!("fixture-worker-{i}");
                s.tenant_id.clone_from(tenant);
                s.current_tenure_days_at_client.clear();
                s.former_direct_employer_ids.clear();
                s
            })
            .collect();
        let weights = OperatorWeights::default_for(tenant, "operator", "operator", 90.0);
        let sandbox = WasmPluginSandbox::new();
        let full = |jobs: &[JobRequisition]| {
            solve_tenant_global_matching(tenant, jobs, &staff, &weights, &[], &sandbox, &[])
        };
        let result = full(&jobs);
        assert_eq!(result.feasible_edges, 25);
        assert_eq!(result.assignments.len(), 5);
        assert_eq!(
            result.optimality_scope,
            staff_matching_solver::OptimalityScope::AllEligibleCandidates
        );
        let delta = solve_incremental_component(
            tenant,
            &jobs[0].job_id,
            &jobs,
            &staff,
            &weights,
            &[],
            &sandbox,
            &[],
        );
        let ids = |result: staff_matching_solver::TenantGlobalMatchResult| {
            result
                .assignments
                .into_iter()
                .map(|m| (m.job_id, m.staff_id))
                .collect::<Vec<_>>()
        };
        assert_eq!(ids(delta), ids(result));

        jobs[0].hourly_pay_yen = 500;
        jobs[1].regional_min_hourly_wage_yen = None;
        jobs[2].hourly_pay_yen = jobs[2].regional_min_hourly_wage_yen.unwrap() as i32;
        let constrained = full(&jobs);
        assert_eq!(constrained.assignments.len(), 3);
        assert!(constrained
            .assignments
            .iter()
            .all(|m| m.job_id != jobs[0].job_id && m.job_id != jobs[1].job_id));
        let proposals = staff_matching_solver::solve_global_matching(
            tenant,
            &staff,
            &jobs[..3],
            &weights,
            &[],
            &sandbox,
            5,
        );
        assert!(!proposals.is_empty());
        assert!(proposals.iter().all(|m| m.job_id == jobs[2].job_id));
        let evaluated =
            evaluate_job_candidates(&jobs[0], &staff, &weights, &[], &sandbox, &[], &[]);
        assert!(evaluated.iter().all(|entry| !entry.eligible));
    }

    #[tokio::test]
    async fn demo_contact_reveal_reports_remaining_budget() {
        let mut state = AppState::new_seeded();
        state.velocity_limiter = VelocityLimiter::new(1);
        let app = build_app(state);
        let reveal = |role: &'static str| {
            app.clone().oneshot(
                Request::post("/api/v1/staff/stf-1001/reveal-pii")
                    .header("content-type", "application/json")
                    .header("x-operator-role", role)
                    .body(Body::from(
                        r#"{"pii_class":"ClassB","business_reason":"Demo budget check"}"#,
                    ))
                    .unwrap(),
            )
        };
        for (role, status, budget) in [
            ("SecurityAdmin", StatusCode::FORBIDDEN, 1),
            ("Operator", StatusCode::OK, 0),
            ("Operator", StatusCode::TOO_MANY_REQUESTS, 0),
        ] {
            let response = reveal(role).await.unwrap();
            assert_eq!(response.status(), status);
            let body = to_bytes(response.into_body(), 65536).await.unwrap();
            let data: serde_json::Value = serde_json::from_slice(&body).unwrap();
            assert_eq!(data["remaining_velocity_budget_15m"], budget);
            assert_eq!(
                data.get("unmasked_data").is_some(),
                status == StatusCode::OK
            );
            if status == StatusCode::TOO_MANY_REQUESTS {
                assert_eq!(data["decision"], "DENY_VELOCITY_LIMIT");
                assert_eq!(data["sentinel_alert_emitted"], false);
                assert!(data.get("business_reason_logged").is_none());
                assert_eq!(data["audit_seq"], 3);
            }
        }
    }

    #[tokio::test]
    async fn demo_stamp_contact_reveal_requires_matching_identity_and_explicit_staff_stamp() {
        let state = AppState::new_seeded();
        let app = build_app(state.clone());
        for (tenant_id, stamp, staff_stamp, status, decision) in [
            (
                seed_data::TENANT_2_ID,
                "stamp-jpe-01",
                Some("stamp-jpe-01"),
                StatusCode::OK,
                Decision::Allow,
            ),
            (
                seed_data::TENANT_3_ID,
                "stamp-jpe-01",
                Some("stamp-jpe-01"),
                StatusCode::FORBIDDEN,
                Decision::DenyCrossTenant,
            ),
            (
                seed_data::TENANT_2_ID,
                "stamp-jpe-02",
                Some("stamp-jpe-01"),
                StatusCode::FORBIDDEN,
                Decision::DenyStampMismatch,
            ),
            (
                seed_data::TENANT_2_ID,
                "stamp-jpe-01",
                None,
                StatusCode::FORBIDDEN,
                Decision::DenyStampMismatch,
            ),
        ] {
            state
                .staff
                .write()
                .unwrap()
                .iter_mut()
                .find(|staff| staff.staff_id == "stf-2001")
                .unwrap()
                .stamp_id = staff_stamp.map(str::to_owned);
            let token = auth::issue_signed_principal_token(
                &state.auth_secret,
                "demo-operator",
                tenant_id,
                stamp,
                AppRole::Operator,
                u64::MAX / 2,
            );
            let response = app
                .clone()
                .oneshot(
                    Request::post("/api/v1/staff/stf-2001/reveal-pii")
                        .header("authorization", format!("Bearer {token}"))
                        .header("content-type", "application/json")
                        .body(Body::from(
                            r#"{"pii_class":"ClassB","business_reason":"Demo stamp scope check"}"#,
                        ))
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), status, "{decision:?}");
            let body = to_bytes(response.into_body(), 65536).await.unwrap();
            let payload: serde_json::Value = serde_json::from_slice(&body).unwrap();
            assert_eq!(payload["decision"], decision.to_lean_str());
            assert_eq!(
                payload.get("unmasked_data").is_some(),
                status == StatusCode::OK
            );
        }
    }

    #[tokio::test]
    async fn audit_chain_returns_the_callers_tenant_chain() {
        let state = AppState::new_seeded();
        let other_tenant = "22222222-2222-2222-2222-222222222222";
        for (tenant_id, staff_id, decision) in [
            (FIXTURE_TENANT, "stf-1001", Decision::Allow),
            (other_tenant, "stf-2001", Decision::DenyInsufficientRole),
            (FIXTURE_TENANT, "stf-1002", Decision::Allow),
        ] {
            state.audit_ledger.append(
                tenant_id,
                "demo-operator",
                AppRole::Operator,
                staff_id,
                PiiClass::ClassB,
                None,
                decision,
                1,
            );
        }
        let app = build_app(state.clone());
        for (tenant_id, expected_staff) in [
            (FIXTURE_TENANT, vec!["stf-1001", "stf-1002"]),
            (other_tenant, vec!["stf-2001"]),
            ("33333333-3333-3333-3333-333333333333", vec![]),
        ] {
            let token = auth::issue_signed_principal_token(
                &state.auth_secret,
                "demo-operator",
                tenant_id,
                "stamp-jpe-01",
                AppRole::Operator,
                u64::MAX / 2,
            );
            let response = app
                .clone()
                .oneshot(
                    Request::get("/api/v1/audit/chain")
                        .header("Authorization", format!("Bearer {token}"))
                        .body(Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::OK);
            let body = to_bytes(response.into_body(), 65536).await.unwrap();
            let data: serde_json::Value = serde_json::from_slice(&body).unwrap();
            assert_eq!(data["verified"], true);
            assert_eq!(data["total_records"], expected_staff.len());
            let records = data["records"].as_array().unwrap();
            assert_eq!(records.len(), expected_staff.len());
            let genesis = "0".repeat(64);
            let mut prev_hash = genesis.as_str();
            for (index, (rec, staff_id)) in records.iter().zip(expected_staff).enumerate() {
                assert_eq!(rec["tenant_id"], tenant_id);
                assert_eq!(rec["target_staff_id"], staff_id);
                assert_eq!(rec["seq"], index + 1);
                assert_eq!(rec["prev_hash"], prev_hash);
                prev_hash = rec["current_hash"].as_str().unwrap();
            }
        }
        let response = app
            .oneshot(
                Request::get("/api/v1/saas/metrics")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let body = to_bytes(response.into_body(), 65536).await.unwrap();
        let data: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(data["audit_chain_verified"], true);
        assert_eq!(data["total_audit_events"], 3);
        assert_eq!(data["demo_denied_reveal_requests_since_start"], 1);
        assert_eq!(
            data.get("sentinel_pii_alerts_last_24h"),
            Some(&serde_json::Value::Null)
        );
    }

    #[tokio::test]
    async fn demo_tenant_registry_does_not_claim_azure_provisioning() {
        let app = build_app(AppState::new_seeded());
        let request = |method, path: &str, body: Option<serde_json::Value>| {
            app.clone().oneshot(
                Request::builder()
                    .method(method)
                    .uri(path)
                    .header("content-type", "application/json")
                    .header("x-operator-role", "SecurityAdmin")
                    .body(body.map_or_else(Body::empty, |value| Body::from(value.to_string())))
                    .unwrap(),
            )
        };
        let read_json = |response: Response| async move {
            let bytes = to_bytes(response.into_body(), 65536).await.unwrap();
            serde_json::from_slice::<serde_json::Value>(&bytes).unwrap()
        };
        let registry = "/api/v1/saas/tenants";
        let create = |slug, mode| {
            request(
                "POST",
                registry,
                Some(serde_json::json!({
                    "tenant_slug": slug, "display_name": "試験デモ", "isolation_mode": mode, "tier": "Enterprise"
                })),
            )
        };

        let created = create("test-demo", "SharedPoolRls").await.unwrap();
        assert_eq!(created.status(), StatusCode::CREATED);
        let payload = read_json(created).await;
        assert_eq!(payload["tenant"]["stack_status"], "not_provisioned_by_demo");
        assert_eq!(payload["stack_plan"]["deployment_scope"], "resource_group");
        assert_eq!(
            payload["stack_plan"]["bicep_template_path"],
            "infra/stacks/tenant-shared-rls.bicep"
        );
        assert_eq!(payload["tenant"]["tags"]["SecurityControl"], "Ignore");
        assert_eq!(payload["tenant"]["tags"]["CostControl"], "Ignore");
        assert!(payload["stack_plan"].get("az_cli_create_command").is_none());
        assert!(payload["stack_plan"].get("az_cli_delete_command").is_none());

        let duplicate = create("test-demo", "DeploymentStamp").await.unwrap();
        assert_eq!(duplicate.status(), StatusCode::CONFLICT);
        let invalid = create("invalid slug", "SharedPoolRls").await.unwrap();
        assert_eq!(invalid.status(), StatusCode::UNPROCESSABLE_ENTITY);
        let list = read_json(request("GET", registry, None).await.unwrap()).await;
        assert_eq!(list["tenants"].as_array().unwrap().len(), 6);
        assert_eq!(list["tenants"][0]["stack_status"], "demo_fixture");

        let seed = request(
            "DELETE",
            &format!("{registry}/{}", seed_data::TENANT_1_ID),
            None,
        )
        .await
        .unwrap();
        assert_eq!(seed.status(), StatusCode::CONFLICT);
        let tenant_id = payload["tenant"]["tenant_id"].as_str().unwrap();
        let removed = request("DELETE", &format!("{registry}/{tenant_id}"), None)
            .await
            .unwrap();
        assert_eq!(removed.status(), StatusCode::OK);
        let removed = read_json(removed).await;
        assert_eq!(removed["deleted"], true);
        assert_eq!(removed["tenant_id"], tenant_id);
        assert_eq!(removed["scope"], "demo_registry");
        assert!(removed.get("stack_action").is_none());
        let stamp = create("test-demo", "DeploymentStamp").await.unwrap();
        assert_eq!(stamp.status(), StatusCode::CREATED);
        let stamp = read_json(stamp).await;
        assert_eq!(stamp["stack_plan"]["deployment_scope"], "subscription");
        assert_eq!(
            stamp["stack_plan"]["bicep_template_path"],
            "infra/stacks/tenant-stamp.bicep"
        );
        let removed_by_slug = request("DELETE", &format!("{registry}/test-demo"), None)
            .await
            .unwrap();
        assert_eq!(removed_by_slug.status(), StatusCode::OK);
        assert_eq!(
            read_json(removed_by_slug).await["tenant_id"],
            stamp["tenant"]["tenant_id"]
        );
        let list = read_json(request("GET", registry, None).await.unwrap()).await;
        assert_eq!(list["tenants"].as_array().unwrap().len(), 5);
    }

    #[tokio::test]
    async fn demo_evidence_records_are_not_verified_or_attributed_by_the_caller() {
        let state = AppState::new_seeded();
        let app = build_app(state.clone());
        let records = || {
            state
                .staff
                .read()
                .unwrap()
                .iter()
                .find(|staff| staff.staff_id == "stf-1001")
                .unwrap()
                .evidence_items
                .len()
        };
        let post = |role: &str, body: serde_json::Value| {
            app.clone().oneshot(
                Request::post("/api/v1/staff/stf-1001/evidence")
                    .header("content-type", "application/json")
                    .header("x-operator-id", "op-b")
                    .header("x-operator-role", role)
                    .body(Body::from(body.to_string()))
                    .unwrap(),
            )
        };
        let initial_count = records();
        let started = chrono::Utc::now();
        let saved = post(
            "Operator",
            serde_json::json!({"kind": "work_fact", "note": "作業記録の申告"}),
        )
        .await
        .unwrap();
        assert_eq!(saved.status(), StatusCode::CREATED);
        let bytes = to_bytes(saved.into_body(), 65536).await.unwrap();
        let payload: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        let added = &payload["added"];
        assert_eq!(added["verification"], "unverified");
        assert_eq!(added["source"], "unspecified");
        assert!(added["observed_on"].is_null());
        assert_eq!(added["recorded_by"], "op-b");
        let created_at =
            chrono::DateTime::parse_from_rfc3339(added["created_at"].as_str().unwrap())
                .unwrap()
                .with_timezone(&chrono::Utc);
        assert!(created_at >= started && created_at <= chrono::Utc::now());
        assert_eq!(payload["evidence_items"][0], *added);

        for (role, extra, status) in [
            (
                "Operator",
                serde_json::json!({"verification": "verified"}),
                StatusCode::UNPROCESSABLE_ENTITY,
            ),
            (
                "Operator",
                serde_json::json!({"operator_id": "op-a"}),
                StatusCode::FORBIDDEN,
            ),
            (
                "FabricAnalyticsReader",
                serde_json::json!({}),
                StatusCode::FORBIDDEN,
            ),
            (
                "Operator",
                serde_json::json!({"observed_on": "2026-02-30"}),
                StatusCode::UNPROCESSABLE_ENTITY,
            ),
            (
                "Operator",
                serde_json::json!({"note": " \n "}),
                StatusCode::UNPROCESSABLE_ENTITY,
            ),
        ] {
            let mut body = serde_json::json!({"kind": "work_fact", "note": "作業記録の申告"});
            body.as_object_mut()
                .unwrap()
                .extend(extra.as_object().unwrap().clone());
            assert_eq!(post(role, body).await.unwrap().status(), status);
            assert_eq!(records(), initial_count + 1);
        }

        let dated = post(
            "BranchManager",
            serde_json::json!({
                "kind": "work_fact", "note": "日付付き作業メモ",
                "source": "authorized_reference", "observed_on": "2026-03-26",
                "verification": "unverified", "operator_id": "op-b"
            }),
        )
        .await
        .unwrap();
        assert_eq!(dated.status(), StatusCode::CREATED);
        let bytes = to_bytes(dated.into_body(), 65536).await.unwrap();
        let payload: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(payload["added"]["observed_on"], "2026-03-26");
        assert_eq!(payload["added"]["source"], "authorized_reference");
        assert_eq!(payload["added"]["verification"], "unverified");
    }

    #[tokio::test]
    async fn demo_operator_directory_stays_in_the_selected_tenant() {
        let app = build_app(AppState::new_seeded());
        let get_directory = |query: &str| {
            app.clone().oneshot(
                Request::get(format!("/api/v1/operators{query}"))
                    .header("x-tenant-id", seed_data::TENANT_2_ID)
                    .body(Body::empty())
                    .unwrap(),
            )
        };
        for query in ["", "?tenant_id=all"] {
            let response = get_directory(query).await.unwrap();
            assert_eq!(response.status(), StatusCode::OK);
            let bytes = to_bytes(response.into_body(), 65536).await.unwrap();
            let directory: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
            let operators = directory["operators"].as_array().unwrap();
            assert_eq!(operators.len(), 5);
            assert_eq!(directory["total_operators"], operators.len());
            assert_eq!(directory["tenant_id"], seed_data::TENANT_2_ID);
            assert!(operators
                .iter()
                .all(|operator| operator["tenant_id"] == seed_data::TENANT_2_ID));
        }
        let mismatched = get_directory(&format!("?tenant_id={}", seed_data::TENANT_1_ID))
            .await
            .unwrap();
        assert_eq!(mismatched.status(), StatusCode::FORBIDDEN);
    }

    #[tokio::test]
    async fn demo_matching_uses_only_the_callers_operator_weights() {
        let app = build_app(AppState::new_seeded());
        let send = |path: &str, body: Option<serde_json::Value>| {
            let request = match body {
                Some(body) => Request::post(path)
                    .header("content-type", "application/json")
                    .body(Body::from(body.to_string())),
                None => Request::get(path).body(Body::empty()),
            };
            app.clone().oneshot(request.unwrap())
        };
        let read_json = |response: Response| async move {
            assert_eq!(response.status(), StatusCode::OK);
            let bytes = to_bytes(response.into_body(), 1024 * 1024).await.unwrap();
            serde_json::from_slice::<serde_json::Value>(&bytes).unwrap()
        };
        let foreign_operator = "op-med-1";
        let candidates = read_json(
            send(
                &format!(
                    "/api/v1/jobs/job-3001/candidates?operator_id={foreign_operator}&limit=10"
                ),
                None,
            )
            .await
            .unwrap(),
        )
        .await;
        let proposals = read_json(
            send(
                "/api/v1/matching/proposals",
                Some(serde_json::json!({"job_id": "job-3001", "operator_id": foreign_operator})),
            )
            .await
            .unwrap(),
        )
        .await;
        let default = OperatorWeights::default_for(
            seed_data::TENANT_1_ID,
            foreign_operator,
            "標準オペレーター",
            90.0,
        );
        for payload in [candidates, proposals] {
            assert_eq!(
                payload["operator_weights"],
                serde_json::to_value(&default).unwrap()
            );
        }

        let allocation = |operator_id| {
            send(
                "/api/v1/matching/global-mcmf",
                Some(serde_json::json!({"delta_job_id": "job-3001", "operator_id": operator_id})),
            )
        };
        let foreign = read_json(allocation(foreign_operator).await.unwrap()).await;
        let unknown = read_json(allocation("demo-unregistered").await.unwrap()).await;
        assert!(!unknown["result"]["assignments"]
            .as_array()
            .unwrap()
            .is_empty());
        assert_eq!(
            foreign["result"]["assignments"],
            unknown["result"]["assignments"]
        );
        assert_eq!(
            foreign["result"]["total_utility_score"],
            unknown["result"]["total_utility_score"]
        );
    }

    #[tokio::test]
    async fn mismatched_feedback_does_not_change_weights_or_history() {
        let state = AppState::new_seeded();
        let app = build_app(state.clone());
        let history_before = state.feedback_history.read().unwrap().len();
        let weights_before = state.operator_weights.read().unwrap()["op-a"].weights_bp;
        for (actor, staff, proposal, status) in [
            (
                "op-b",
                "stf-1002",
                "prop-JOB-TYO-3001-STF-TYO-1002",
                StatusCode::FORBIDDEN,
            ),
            (
                "op-a",
                "stf-2001",
                "prop-JOB-TYO-3001-STF-TYO-1002",
                StatusCode::NOT_FOUND,
            ),
            (
                "op-a",
                "stf-1002",
                "nonexistent-proposal",
                StatusCode::NOT_FOUND,
            ),
        ] {
            let response = app
                .clone()
                .oneshot(
                    Request::builder()
                        .method("POST")
                        .uri("/api/v1/matching/feedback")
                        .header("content-type", "application/json")
                        .body(Body::from(
                            serde_json::json!({
                                "operator_id": actor, "job_id": "job-3001", "staff_id": staff,
                                "proposal_id": proposal, "verdict": "ACCEPT"
                            })
                            .to_string(),
                        ))
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), status);
        }
        assert_eq!(state.feedback_history.read().unwrap().len(), history_before);
        assert_eq!(
            state.operator_weights.read().unwrap()["op-a"].weights_bp,
            weights_before
        );
        let deletion = app
            .oneshot(
                Request::builder()
                    .method("DELETE")
                    .uri("/api/v1/saas/tenants/11111111-1111-1111-1111-111111111111")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(deletion.status(), StatusCode::FORBIDDEN);
    }

    #[tokio::test]
    async fn introductions_enforce_current_matching_eligibility_and_agreed_wage() {
        let state = AppState::new_seeded();
        let app = build_app(state.clone());
        let post = |path, body: serde_json::Value| {
            app.clone().oneshot(
                Request::post(path)
                    .header("content-type", "application/json")
                    .body(Body::from(body.to_string()))
                    .unwrap(),
            )
        };
        let snapshot = || serde_json::to_value(&*state.introductions.read().unwrap()).unwrap();
        let initial = snapshot();
        for (job_id, staff_id) in [
            ("job-3004-prohibited", "stf-1001"),
            ("job-3001", "stf-1005-conflict"),
        ] {
            let rejected = post(
                "/api/v1/introductions",
                serde_json::json!({ "job_id": job_id, "staff_id": staff_id }),
            )
            .await
            .unwrap();
            assert_eq!(
                rejected.status(),
                StatusCode::UNPROCESSABLE_ENTITY,
                "{job_id}/{staff_id}"
            );
            let bytes = to_bytes(rejected.into_body(), 65536).await.unwrap();
            let error: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
            assert_eq!(error["error"], "INTRODUCTION_PAIR_INELIGIBLE");
            assert_eq!(snapshot(), initial);
        }

        let confirm = |wage| {
            post(
                "/api/v1/introductions/intro-5001/action",
                serde_json::json!({ "action": "confirm_placement", "agreed_hourly_pay_yen": wage }),
            )
        };
        let update_job = |job_id: &str, status: &str| {
            let mut jobs = state.jobs.write().unwrap();
            let job = jobs.iter_mut().find(|job| job.job_id == job_id).unwrap();
            job.status = status.to_owned();
            job.regional_min_hourly_wage_yen.unwrap()
        };
        let minimum = update_job("job-3003", "open");
        assert_eq!(
            confirm(minimum - 1).await.unwrap().status(),
            StatusCode::UNPROCESSABLE_ENTITY
        );
        update_job("job-3003", "closed");
        assert_eq!(
            confirm(minimum).await.unwrap().status(),
            StatusCode::UNPROCESSABLE_ENTITY
        );
        assert_eq!(snapshot(), initial);
        update_job("job-3003", "open");
        let accepted = confirm(minimum).await.unwrap();
        assert_eq!(accepted.status(), StatusCode::OK);
        let bytes = to_bytes(accepted.into_body(), 65536).await.unwrap();
        let result: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(result["introduction"]["agreed_hourly_pay_yen"], minimum);
        assert_eq!(snapshot()[0]["status"], "placed");

        let register = |note| {
            post(
                "/api/v1/introductions",
                serde_json::json!({ "job_id": "job-3001", "staff_id": "stf-1001", "note": note }),
            )
        };
        let created = register("initial note").await.unwrap();
        assert_eq!(created.status(), StatusCode::CREATED);
        let bytes = to_bytes(created.into_body(), 65536).await.unwrap();
        let original: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        let intro_id = original["introduction"]["intro_id"].as_str().unwrap();
        update_job("job-3001", "closed");
        let existing = register("replacement note").await.unwrap();
        assert_eq!(existing.status(), StatusCode::OK);
        let bytes = to_bytes(existing.into_body(), 65536).await.unwrap();
        let duplicate: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(duplicate["created"], false);
        assert_eq!(duplicate["introduction"], original["introduction"]);
        let cancelled = post(
            &format!("/api/v1/introductions/{intro_id}/action"),
            serde_json::json!({ "action": "cancel" }),
        )
        .await
        .unwrap();
        assert_eq!(cancelled.status(), StatusCode::OK);
        assert_eq!(snapshot()[0]["status"], "cancelled");
    }

    #[tokio::test]
    async fn introductions_require_recorded_consent_and_do_not_reopen_terminal_records() {
        let state = AppState::new_seeded();
        let app = build_app(state.clone());
        let post = |path: String, body: serde_json::Value| {
            app.clone().oneshot(
                Request::post(path)
                    .header("content-type", "application/json")
                    .body(Body::from(body.to_string()))
                    .unwrap(),
            )
        };
        let create = |job_id: &str| {
            let response = post(
                "/api/v1/introductions".into(),
                serde_json::json!({ "job_id": job_id, "staff_id": "stf-1001" }),
            );
            async move {
                let response = response.await.unwrap();
                assert_eq!(response.status(), StatusCode::CREATED);
                let body = to_bytes(response.into_body(), 65536).await.unwrap();
                let receipt: serde_json::Value = serde_json::from_slice(&body).unwrap();
                receipt["introduction"]["intro_id"]
                    .as_str()
                    .unwrap()
                    .to_owned()
            }
        };
        let dispatch_id = create("job-3001").await;
        let placement_id = create("job-3003").await;
        let (dispatch_id, placement_id) = (dispatch_id.as_str(), placement_id.as_str());
        let action = |id: &str, action: &str| {
            post(
                format!("/api/v1/introductions/{id}/action"),
                serde_json::json!({ "action": action }),
            )
        };
        let snapshot = |id: &str| {
            serde_json::to_value(
                state
                    .introductions
                    .read()
                    .unwrap()
                    .iter()
                    .find(|record| record.intro_id == id)
                    .unwrap(),
            )
            .unwrap()
        };
        for (id, command, status) in [
            (
                dispatch_id,
                "unsupported_action",
                StatusCode::UNPROCESSABLE_ENTITY,
            ),
            (dispatch_id, "record_consent", StatusCode::CONFLICT),
            (dispatch_id, "confirm_placement", StatusCode::CONFLICT),
            (dispatch_id, "propose_interview", StatusCode::BAD_REQUEST),
            (placement_id, "propose_interview", StatusCode::CONFLICT),
        ] {
            let before = snapshot(id);
            let response = action(id, command).await.unwrap();
            assert_eq!(response.status(), status, "{command}");
            if status == StatusCode::BAD_REQUEST {
                let body = to_bytes(response.into_body(), 65536).await.unwrap();
                let error: serde_json::Value = serde_json::from_slice(&body).unwrap();
                assert_eq!(error["error"], "PRIOR_INTERVIEW_REQUIRES_PLACEMENT");
            }
            assert_eq!(snapshot(id), before, "{command} changed a rejected record");
        }
        for (id, command, status, consent) in [
            (dispatch_id, "request_consent", "requested", false),
            (dispatch_id, "record_consent", "consented", true),
            (dispatch_id, "confirm_assignment", "placed", true),
            (placement_id, "request_consent", "requested", false),
            (placement_id, "record_consent", "consented", true),
            (
                placement_id,
                "propose_interview",
                "interview_scheduled",
                true,
            ),
            (placement_id, "cancel", "cancelled", true),
        ] {
            let response = action(id, command).await.unwrap();
            assert_eq!(response.status(), StatusCode::OK, "{command}");
            let body = to_bytes(response.into_body(), 65536).await.unwrap();
            let receipt: serde_json::Value = serde_json::from_slice(&body).unwrap();
            assert_eq!(receipt["introduction"], snapshot(id));
            assert_eq!(receipt["introduction"]["status"], status);
            assert_eq!(receipt["introduction"]["candidate_consent"], consent);
        }
        for (id, command) in [(dispatch_id, "cancel"), (placement_id, "request_consent")] {
            let before = snapshot(id);
            assert_eq!(
                action(id, command).await.unwrap().status(),
                StatusCode::CONFLICT
            );
            assert_eq!(snapshot(id), before);
        }
    }

    #[tokio::test]
    async fn copilot_examples_do_not_process_prompts_or_claim_live_checks() {
        let app = build_app(AppState::new_seeded());
        let post = |body: serde_json::Value| {
            app.clone().oneshot(
                Request::post("/api/v1/copilot/assist")
                    .header("content-type", "application/json")
                    .body(Body::from(body.to_string()))
                    .unwrap(),
            )
        };
        for (mode, example_field) in [
            ("query_parse", "max_commute_minutes"),
            ("proposal_explain", "final_score"),
            ("scout_draft", "hourly_pay_yen"),
            ("onboarding_guide", "example_steps"),
        ] {
            let mut replies = Vec::new();
            for body in [
                serde_json::json!({ "mode": mode }),
                serde_json::json!({
                    "mode": mode,
                    "prompt": "synthetic input not used by the example",
                    "operator_id": "unrelated-fixture-operator"
                }),
            ] {
                let response = post(body).await.unwrap();
                assert_eq!(response.status(), StatusCode::OK);
                let bytes = to_bytes(response.into_body(), 65536).await.unwrap();
                replies.push(serde_json::from_slice::<serde_json::Value>(&bytes).unwrap());
            }
            assert_eq!(replies[0], replies[1]);
            let reply = &replies[0];
            assert_eq!(reply["mode"], mode);
            assert_eq!(reply["assist_source"], "demo_fixture");
            assert_eq!(reply["llm_called"], false);
            assert_eq!(
                reply.get("pii_scrubbed_before_llm"),
                Some(&serde_json::Value::Null)
            );
            assert!(reply.get("compliance_checks").is_none());
            assert!(reply["structured_filters"].get(example_field).is_some());
        }
        assert_eq!(
            post(serde_json::json!({ "mode": "unknown_example" }))
                .await
                .unwrap()
                .status(),
            StatusCode::UNPROCESSABLE_ENTITY
        );
    }

    #[tokio::test]
    async fn health_and_master_data_and_matching_and_fabric_iq_endpoints_succeed() {
        let mut state = AppState::new_seeded();
        state.horizon_repo = HorizonDbRepository::with_connection_config(None, "require");
        state.horizon_repo.primary_endpoint = None;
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
        assert_eq!(
            json.get("horizon_db_cluster_resource_id"),
            Some(&serde_json::Value::Null)
        );
        assert_eq!(
            json.get("horizon_db_cluster_state"),
            Some(&serde_json::Value::Null)
        );
        assert_eq!(
            json["horizon_db_wire_connection_state"],
            "DEMO_IN_MEMORY_MODE"
        );
        assert_eq!(
            json["horizon_db_expected_schemas"],
            serde_json::json!(REQUIRED_HORIZON_SCHEMAS)
        );

        // 2. Matching proposals endpoint filters out prohibited construction job & 1095-day conflict staff
        let res = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/matching/proposals")
                    .header("content-type", "application/json")
                    .body(Body::from(r#"{"operator_id":"op-a","top_k":5}"#))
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

        // 4. Demo Fabric analytics ignores free text and returns no live evidence.
        let fab_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/fabric/nl-analytics")
                    .header("content-type", "application/json")
                    .body(Body::from(
                        r#"{"question":"This prompt must not be used or echoed"}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(fab_res.status(), StatusCode::OK);
        let body = to_bytes(fab_res.into_body(), 64 * 1024).await.unwrap();
        let fabric: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(fabric["analysis_source"], "demo_fixture");
        assert_eq!(
            fabric.get("executed_dax_query"),
            Some(&serde_json::Value::Null)
        );
        let grounding: serde_json::Value = serde_json::from_str(include_str!(
            "../../../fabric/copilot-iq/copilot-grounding.json"
        ))
        .unwrap();
        let scenario = grounding["goldenAnalyticalScenarios"]
            .as_array()
            .unwrap()
            .iter()
            .find(|scenario| scenario["scenarioId"] == "SCENARIO-OP-RETENTION-GAP-01")
            .unwrap();
        assert_eq!(fabric["example_dax_query"], scenario["exampleDaxQuery"]);
        assert!(fabric.get("question").is_none());
        for field in [
            "fabric_rls_applied",
            "ols_hidden_columns",
            "min_cohort_size_in_result",
            "lean4_invariant_enforced",
        ] {
            assert_eq!(
                fabric["privacy_governance"].get(field),
                Some(&serde_json::Value::Null)
            );
        }

        // 5. Verify RBAC role header (x-operator-role) dynamically changes PII projection across all 5 roles
        for (role_hdr, expected_mode, expect_b, expect_a) in [
            (
                "Operator",
                "OPERATOR_DEFAULT_MASKED_CLASS_B_VELOCITY_GATED",
                false,
                false,
            ),
            (
                "BranchManager",
                "BRANCH_MANAGER_CLASS_B_REVEALED_CLASS_A_BLOCKED",
                true,
                false,
            ),
            (
                "ComplianceOfficer",
                "COMPLIANCE_OFFICER_CLASS_A_AND_B_PRIVILEGED_REVEAL",
                true,
                true,
            ),
            (
                "SecurityAdmin",
                "SECURITY_ADMIN_SOD_MASKED_NO_PII_DECRYPTION",
                false,
                false,
            ),
            (
                "FabricAnalyticsReader",
                "FABRIC_ANALYTICS_K_ANONYMIZED_PII_PROHIBITED",
                false,
                false,
            ),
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
            assert_eq!(
                role_json["staff"]["unmasked_pii_class_b"].is_object(),
                expect_b
            );
            assert_eq!(
                role_json["staff"]["unmasked_pii_class_a"].is_object(),
                expect_a
            );
        }
    }

    #[tokio::test]
    async fn operator_job_search_selection_and_candidate_matching_workflow_succeeds() {
        let mut state = AppState::new_seeded();
        state.horizon_repo =
            HorizonDbRepository::with_connection_config(Some("invalid-config".into()), "require");
        state.horizon_repo.cluster_name = None;
        state.horizon_repo.readonly_endpoint = None;
        let app = build_app(state);

        // Step 0: Verify 5 tenants and the selected tenant's 5 operators, 1,000 jobs, and 500 staff.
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
        assert_eq!(ops_json["total_operators"], 5);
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
        let all_jobs_body = to_bytes(all_jobs_res.into_body(), 1024 * 8192)
            .await
            .unwrap();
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
        let cand_body = to_bytes(cand_res.into_body(), 4 * 1024 * 1024)
            .await
            .unwrap();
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
        assert!(
            candidates[0]["commute"]["public_points"]
                .as_array()
                .unwrap()
                .len()
                >= 4
        );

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
        let eligible_only_body = to_bytes(eligible_only_res.into_body(), 4 * 1024 * 1024)
            .await
            .unwrap();
        let eligible_only_json: serde_json::Value =
            serde_json::from_slice(&eligible_only_body).unwrap();
        assert_eq!(eligible_only_json["summary"]["total_evaluated"], 500);
        assert_eq!(
            eligible_only_json["candidates"].as_array().unwrap().len(),
            499
        );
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
                        r#"{"kind":"work_fact","source":"authorized_reference","note":"決済基盤での追加実績を確認"}"#,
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
                    .uri(format!("/api/v1/introductions/{}/action", intro_id))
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
        assert_eq!(hdb_json.get("cluster_name"), Some(&serde_json::Value::Null));
        assert_eq!(
            hdb_json.get("readonly_replica_endpoint"),
            Some(&serde_json::Value::Null)
        );
        assert_eq!(hdb_json["wire_connection_state"], "DISCONNECTED");
        assert_eq!(hdb_json["azure_resource_verified"], false);
        assert_eq!(
            hdb_json["architecture_source"],
            "demo_configuration_and_fixtures"
        );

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
        assert!(
            contract_json["dispatch_contracts"]
                .as_array()
                .unwrap()
                .len()
                >= 2
        );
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

    #[tokio::test]
    async fn production_rejects_invalid_claims_and_allocation_actor_before_db_access() {
        const USER: &str = "00000000-0000-0000-0000-000000000099";
        let state = AppState::new_production(
            HorizonDbRepository::with_connection_config(None, "require"),
            FIXTURE_SIGNING_SECRET,
        )
        .unwrap();
        let app = build_app(state);

        for (user, tenant, role, body) in [
            ("invalid-user", FIXTURE_TENANT, AppRole::Operator, None),
            (USER, "invalid-tenant", AppRole::Operator, None),
            (USER, FIXTURE_TENANT, AppRole::ComplianceOfficer, Some("{}")),
            (
                USER,
                FIXTURE_TENANT,
                AppRole::Operator,
                Some(r#"{"operator_id":"00000000-0000-0000-0000-000000000098"}"#),
            ),
        ] {
            let token = auth::issue_signed_principal_token(
                FIXTURE_SIGNING_SECRET,
                user,
                tenant,
                "shared",
                role,
                u64::MAX / 2,
            );
            let request = Request::builder().header("authorization", format!("Bearer {token}"));
            let request = match body {
                Some(json) => request
                    .method("POST")
                    .uri("/api/v1/matching/global-mcmf")
                    .header("content-type", "application/json")
                    .body(Body::from(json)),
                None => request.uri("/api/v1/jobs").body(Body::empty()),
            }
            .unwrap();
            let response = app.clone().oneshot(request).await.unwrap();
            let status = response.status();
            let body = to_bytes(response.into_body(), 4096).await.unwrap();
            let json: serde_json::Value = serde_json::from_slice(&body).unwrap();
            assert_eq!(status, StatusCode::FORBIDDEN, "{role:?}: {json}");
            assert_eq!(json["error"], "TENANT_MEMBERSHIP_REQUIRED");
        }
    }

    #[tokio::test]
    async fn production_allocation_rejects_overlap_without_blocking_reads() {
        use std::time::Duration;
        use tokio::{net::TcpListener, time::timeout};

        const DEADLINE: Duration = Duration::from_secs(3);
        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let app = build_app(
            AppState::new_production(
                HorizonDbRepository::with_connection_config(
                    Some(format!("host=127.0.0.1 port={port} user=fixture")),
                    "require",
                ),
                FIXTURE_SIGNING_SECRET,
            )
            .unwrap(),
        );
        let accept = || async {
            timeout(DEADLINE, listener.accept())
                .await
                .unwrap()
                .unwrap()
                .0
        };

        let first = tokio::spawn(
            app.clone()
                .oneshot(production_fixture_allocation(FIXTURE_OPERATOR)),
        );
        let _stalled_db = accept().await;

        let mut delta = production_fixture_allocation(FIXTURE_OVERSIZED_OPERATOR);
        *delta.body_mut() =
            Body::from(r#"{"delta_job_id":"cccccccc-0001-0001-0001-000000000001"}"#);
        let busy = tokio::select! {
            biased;
            connection = listener.accept() => {
                panic!("overlapping allocation reached PostgreSQL: {connection:?}");
            }
            response = timeout(DEADLINE, app.clone().oneshot(delta)) => response.unwrap().unwrap(),
        };
        assert_eq!(busy.status(), StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(busy.headers()[axum::http::header::RETRY_AFTER], "1");
        let body = to_bytes(busy.into_body(), 4096).await.unwrap();
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&body).unwrap(),
            serde_json::json!({"error": "ALLOCATION_BUSY"})
        );

        let mut anonymous = production_fixture_allocation(FIXTURE_OPERATOR);
        anonymous.headers_mut().remove("authorization");
        let response = app.clone().oneshot(anonymous).await.unwrap();
        assert_eq!(response.status(), StatusCode::UNAUTHORIZED);

        let job_read = tokio::spawn(
            app.clone().oneshot(
                Request::get("/api/v1/jobs")
                    .header(
                        "authorization",
                        format!("Bearer {}", production_fixture_token(FIXTURE_OPERATOR)),
                    )
                    .body(Body::empty())
                    .unwrap(),
            ),
        );
        drop(accept().await);
        let response = timeout(DEADLINE, job_read).await.unwrap().unwrap().unwrap();
        assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
        assert!(!response
            .headers()
            .contains_key(axum::http::header::RETRY_AFTER));

        first.abort();
        assert!(first.await.unwrap_err().is_cancelled());
        let retry = tokio::spawn(app.oneshot(production_fixture_allocation(FIXTURE_OPERATOR)));
        drop(accept().await);
        let response = timeout(DEADLINE, retry).await.unwrap().unwrap().unwrap();
        assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
        let body = to_bytes(response.into_body(), 4096).await.unwrap();
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&body).unwrap(),
            serde_json::json!({"error": "DATABASE_UNAVAILABLE"})
        );
    }

    #[tokio::test]
    async fn production_mode_enforces_bearer_auth_blocks_spoofing_and_reports_honest_readiness() {
        const SECRET: &str = "test-only-principal-signing-secret-1234";
        assert!(
            AppState::new_production(HorizonDbRepository::default(), DEFAULT_DEV_AUTH_SECRET)
                .is_err()
        );
        let state = AppState::new_production(
            HorizonDbRepository::with_connection_config(None, "require"),
            SECRET,
        )
        .unwrap();
        assert!(state.staff.read().unwrap().is_empty());
        assert!(state.jobs.read().unwrap().is_empty());
        let app = build_app(state);

        // 1. /api/v1/readyz returns 503 Service Unavailable when DATABASE_URL is missing in Production
        let readyz_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/readyz")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(readyz_res.status(), StatusCode::SERVICE_UNAVAILABLE);
        let readyz_body = to_bytes(readyz_res.into_body(), 1024 * 16).await.unwrap();
        let readyz_json: serde_json::Value = serde_json::from_slice(&readyz_body).unwrap();
        assert_eq!(readyz_json["ready"], false);
        assert_eq!(readyz_json["demo_fallback_active"], false);

        // 2. Unauthenticated request in Production returns 401 Unauthorized even if x-tenant-id is sent
        let unauth_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/jobs")
                    .header("x-tenant-id", "11111111-1111-1111-1111-111111111111")
                    .header("x-operator-role", "ComplianceOfficer")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(unauth_res.status(), StatusCode::UNAUTHORIZED);

        // 3. Issue a valid shared-RLS HMAC-SHA256 signed token for Tenant 1, Operator
        let token = auth::issue_signed_principal_token(
            SECRET,
            "00000000-0000-0000-0000-000000000001",
            "11111111-1111-1111-1111-111111111111",
            "shared",
            AppRole::Operator,
            u64::MAX / 2,
        );

        let demo_directory = app
            .clone()
            .oneshot(
                Request::get("/api/v1/operators")
                    .header("authorization", format!("Bearer {token}"))
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(demo_directory.status(), StatusCode::NOT_FOUND);

        // 4. Cross-tenant spoofing attempt via query param or header returns 403 Forbidden
        let spoof_tenant_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/jobs?tenant_id=22222222-2222-2222-2222-222222222222")
                    .header("authorization", format!("Bearer {}", token))
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(spoof_tenant_res.status(), StatusCode::FORBIDDEN);

        // 5. Role elevation attempt via x-operator-role header returns 403 Forbidden
        let spoof_role_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/staff/00000000-0000-0000-0000-000000000002")
                    .header("authorization", format!("Bearer {}", token))
                    .header("x-operator-role", "ComplianceOfficer")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(spoof_role_res.status(), StatusCode::FORBIDDEN);

        // A valid request cannot fall back to demo data when PostgreSQL is down.
        let valid_res = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/staff/00000000-0000-0000-0000-000000000002")
                    .header("authorization", format!("Bearer {}", token))
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(valid_res.status(), StatusCode::SERVICE_UNAVAILABLE);
    }

    #[tokio::test]
    async fn latest_feedback_replaces_an_earlier_verdict_for_the_same_pair() {
        let state = AppState::new_seeded();
        state
            .staff
            .write()
            .unwrap()
            .retain(|staff| staff.staff_id == "stf-1001");
        let app = build_app(state);
        let read_candidate = || async {
            let response = app
                .clone()
                .oneshot(
                    Request::get("/api/v1/jobs/job-3001/candidates?operator_id=op-a")
                        .body(Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(response.status(), StatusCode::OK);
            let payload: serde_json::Value = serde_json::from_slice(
                &to_bytes(response.into_body(), 4 * 1024 * 1024)
                    .await
                    .unwrap(),
            )
            .unwrap();
            payload["candidates"]
                .as_array()
                .unwrap()
                .iter()
                .find(|candidate| candidate["staff_id"] == "stf-1001")
                .unwrap()
                .clone()
        };

        let before = read_candidate().await;
        assert_eq!(before["feedback_history"][0]["verdict"], "ACCEPT");
        let response = app
            .clone()
            .oneshot(
                Request::post("/api/v1/matching/feedback")
                    .header("content-type", "application/json")
                    .body(Body::from(
                        serde_json::json!({
                            "proposal_id": "prop-JOB-TYO-3001-STF-TYO-1001",
                            "verdict": "REJECT",
                            "reason_code": "PRIOR_CLIENT_SUCCESS"
                        })
                        .to_string(),
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);

        let after = read_candidate().await;
        assert_eq!(after["feedback_history"][0]["verdict"], "REJECT");
        assert_eq!(after["feedback_history"][1], before["feedback_history"][0]);
        assert!(after["final_score"].as_f64().unwrap() < before["final_score"].as_f64().unwrap());

        let response = app
            .oneshot(
                Request::post("/api/v1/matching/proposals")
                    .header("content-type", "application/json")
                    .body(Body::from(
                        r#"{"job_id":"job-3001","operator_id":"op-a","top_k":1}"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let payload: serde_json::Value = serde_json::from_slice(
            &to_bytes(response.into_body(), 4 * 1024 * 1024)
                .await
                .unwrap(),
        )
        .unwrap();
        let proposal = payload["proposals"]
            .as_array()
            .unwrap()
            .iter()
            .find(|proposal| proposal["staff_id"] == "stf-1001")
            .expect("eligible evaluated pair should still be in the shortlist");
        assert_eq!(proposal["personalized_score"], after["personalized_score"]);
        assert_eq!(proposal["final_score"], after["final_score"]);
    }

    #[tokio::test]
    async fn natural_language_feedback_reranks_the_pair_even_when_weights_are_held() {
        let app = build_app(AppState::new_seeded());

        // 1. Check baseline score of stf-1002 on job-3001 for op-a and op-b
        let before_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/jobs/job-3001/candidates?operator_id=op-a")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(before_res.status(), StatusCode::OK);
        let before_json: serde_json::Value = serde_json::from_slice(
            &to_bytes(before_res.into_body(), 4 * 1024 * 1024)
                .await
                .unwrap(),
        )
        .unwrap();
        let stf1002_before = before_json["candidates"]
            .as_array()
            .unwrap()
            .iter()
            .find(|c| c["staff_id"] == "stf-1002")
            .unwrap()["final_score"]
            .as_f64()
            .unwrap();

        // 2. Submit natural-language REJECT feedback without hardcoding a legacy reason_code
        let fb_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/matching/feedback")
                    .header("content-type", "application/json")
                    .body(Body::from(
                        r#"{
                            "operator_id": "op-a",
                            "proposal_id": "prop-JOB-TYO-3001-STF-TYO-1002",
                            "job_id": "job-3001",
                            "staff_id": "stf-1002",
                            "verdict": "REJECT",
                            "reason_code": "NATURAL_LANGUAGE_AUTO",
                            "note": "スキル経験は十分だが、自宅駅から東京駅まで乗換負担が大きく希望時給も予算と乖離しているため見送り"
                        }"#,
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(fb_res.status(), StatusCode::OK);
        let fb_json: serde_json::Value =
            serde_json::from_slice(&to_bytes(fb_res.into_body(), 64 * 1024).await.unwrap())
                .unwrap();
        assert_eq!(
            fb_json["learning_result"]["primary_weight_direction_verified"],
            true
        );
        assert_eq!(
            fb_json["learning_result"]["weight_update_blocked_by_score_direction"],
            true
        );
        assert_eq!(
            fb_json["operator_weights"]["weights_bp"],
            before_json["operator_weights"]["weights_bp"]
        );
        assert!(
            fb_json["feedback_entry"]["extracted_tags"]
                .as_array()
                .unwrap()
                .len()
                >= 2
        );
        assert_eq!(fb_json["feedback_entry"]["staff_id"], "stf-1002");

        // 3. Re-evaluate candidates for op-a: stf-1002 score drops and natural-language note appears in reasons & feedback_history
        let after_opa_res = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/jobs/job-3001/candidates?operator_id=op-a")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        let after_opa_json: serde_json::Value = serde_json::from_slice(
            &to_bytes(after_opa_res.into_body(), 4 * 1024 * 1024)
                .await
                .unwrap(),
        )
        .unwrap();
        let stf1002_after_opa = after_opa_json["candidates"]
            .as_array()
            .unwrap()
            .iter()
            .find(|c| c["staff_id"] == "stf-1002")
            .unwrap();
        assert!(
            stf1002_after_opa["final_score"].as_f64().unwrap() < stf1002_before,
            "REJECT feedback by op-a must lower stf-1002 final_score for op-a"
        );
        assert!(serde_json::to_string(&stf1002_after_opa["reasons"])
            .unwrap()
            .contains("乗換負担が大きく"));
        assert_eq!(
            stf1002_after_opa["feedback_history"][0]["verdict"],
            "REJECT"
        );

        // 4. Verify op-b's direct pair delta is isolated from op-a's REJECT
        let after_opb_res = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/jobs/job-3001/candidates?operator_id=op-b")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        let after_opb_json: serde_json::Value = serde_json::from_slice(
            &to_bytes(after_opb_res.into_body(), 4 * 1024 * 1024)
                .await
                .unwrap(),
        )
        .unwrap();
        let stf1002_after_opb = after_opb_json["candidates"]
            .as_array()
            .unwrap()
            .iter()
            .find(|c| c["staff_id"] == "stf-1002")
            .unwrap();
        assert!(
            stf1002_after_opb["final_score"].as_f64().unwrap()
                > stf1002_after_opa["final_score"].as_f64().unwrap()
        );
    }
}
