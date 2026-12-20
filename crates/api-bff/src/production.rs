use crate::{auth::AuthenticatedPrincipal, readyz_handler, AppState};
use axum::{
    extract::{Path, Query, State},
    http::{header::RETRY_AFTER, HeaderMap, HeaderValue, StatusCode},
    response::{IntoResponse, Response},
    routing::{get, post},
    Extension, Json, Router,
};
use serde::Deserialize;
use serde_json::{json, Value};
use staff_matching_domain::AppRole;
use staff_matching_solver::{try_solve_bipartite_allocation, BipartiteCandidateEdge};
use std::{collections::BTreeMap, sync::Arc};
use tokio::sync::Semaphore;
use tokio_postgres::{error::SqlState, Client, IsolationLevel, Transaction};
use uuid::Uuid;

pub(super) fn router() -> Router<AppState> {
    Router::new()
        .route(
            "/api/v1/health",
            get(|| async { Json(json!({"status":"ok","execution_mode":"production"})) }),
        )
        .route("/api/v1/readyz", get(readyz_handler))
        .route("/api/v1/jobs", get(jobs))
        .route("/api/v1/jobs/{id}", get(job))
        .route("/api/v1/jobs/{id}/candidates", get(job_candidates))
        .route(
            "/api/v1/matching/evaluation-snapshots/{id}/verdict",
            post(record_evaluation),
        )
        .route("/api/v1/staff", get(staff))
        .route("/api/v1/staff/{id}", get(staff_member))
        .route(
            "/api/v1/matching/global-mcmf",
            post(allocate).layer(Extension(Arc::new(Semaphore::new(1)))),
        )
}

struct RequestError(StatusCode, &'static str);

impl IntoResponse for RequestError {
    fn into_response(self) -> Response {
        (self.0, Json(json!({"error": self.1}))).into_response()
    }
}

type ApiResult = Result<Json<Value>, Response>;

fn unavailable(err: impl std::fmt::Display) -> Response {
    tracing::error!(%err, "Production database operation failed");
    RequestError(StatusCode::SERVICE_UNAVAILABLE, "DATABASE_UNAVAILABLE").into_response()
}

fn forbidden() -> Response {
    RequestError(StatusCode::FORBIDDEN, "TENANT_MEMBERSHIP_REQUIRED").into_response()
}

fn resource_not_found() -> Response {
    RequestError(StatusCode::NOT_FOUND, "RESOURCE_NOT_FOUND").into_response()
}

const MAX_DISPATCH_EDGES: i64 = 25_000;

fn graph_limit_exceeded() -> Response {
    RequestError(
        StatusCode::UNPROCESSABLE_ENTITY,
        "ALLOCATION_GRAPH_LIMIT_EXCEEDED",
    )
    .into_response()
}

struct TenantPrincipal {
    claims: AuthenticatedPrincipal,
    tenant: Uuid,
    user: Uuid,
    generation: i64,
}

fn authorize(
    state: &AppState,
    headers: &HeaderMap,
    tenant: Option<&str>,
) -> Result<TenantPrincipal, Response> {
    let claims = state
        .authenticate(headers, tenant)
        .map_err(IntoResponse::into_response)?;
    if claims.stamp_id != "shared"
        && !matches!(Uuid::parse_str(&claims.stamp_id), Ok(id) if id.to_string() == claims.stamp_id)
    {
        return Err(forbidden());
    }
    if claims.role == AppRole::FabricAnalyticsReader {
        return Err(crate::auth::AuthError::InsufficientRole.into_response());
    }
    let tenant = claims.tenant_id.parse().map_err(|_| forbidden())?;
    let user = claims.principal_id.parse().map_err(|_| forbidden())?;
    let generation = claims.placement_generation.ok_or_else(forbidden)?;
    Ok(TenantPrincipal {
        claims,
        tenant,
        user,
        generation,
    })
}

fn authorize_matching_actor(
    state: &AppState,
    headers: &HeaderMap,
    tenant: Option<&str>,
    operator: Option<&str>,
) -> Result<TenantPrincipal, Response> {
    let principal = authorize(state, headers, tenant)?;
    if !matches!(
        principal.claims.role,
        AppRole::Operator | AppRole::BranchManager
    ) || operator.is_some_and(|id| id != principal.claims.principal_id)
    {
        return Err(forbidden());
    }
    Ok(principal)
}

async fn tenant_transaction<'a>(
    client: &'a mut Client,
    principal: &TenantPrincipal,
) -> Result<(Transaction<'a>, Vec<Uuid>), Response> {
    let role = match principal.claims.role {
        AppRole::Operator => "tenant_operator",
        AppRole::BranchManager => "tenant_branch_manager",
        AppRole::SecurityAdmin => "tenant_security_admin",
        AppRole::ComplianceOfficer => "tenant_finance",
        AppRole::FabricAnalyticsReader => "tenant_analyst",
    };

    let tx = client
        .build_transaction()
        // PostgreSQL row locks require a read/write transaction. The runtime
        // role still has no application table write privileges.
        .read_only(false)
        .isolation_level(IsolationLevel::RepeatableRead)
        .start()
        .await
        .map_err(unavailable)?;
    tx.query_one(
        "SELECT set_config('app.current_tenant_id', $1, true), \
                set_config('app.user_id', $2, true), \
                set_config('app.current_role', $3, true), \
                set_config('app.placement_generation', $4::bigint::text, true), \
                set_config('app.current_stamp_id', $5, true), \
                set_config('statement_timeout', '5000', true)",
        &[
            &principal.claims.tenant_id,
            &principal.claims.principal_id,
            &principal.claims.role.to_lean_str(),
            &principal.generation,
            &principal.claims.stamp_id,
        ],
    )
    .await
    .map_err(unavailable)?;
    let locked: bool = tx
        .query_one(
            "SELECT saas_control.lock_routed_placement($1, $2, $3)",
            &[
                &principal.tenant,
                &principal.generation,
                &principal.claims.stamp_id,
            ],
        )
        .await
        .map_err(unavailable)?
        .get(0);
    if !locked {
        return Err(forbidden());
    }
    let membership = tx
        .query_opt(
            "SELECT assigned_branch_ids FROM saas_control.tenant_user_roles r \
         JOIN saas_control.tenants t USING (tenant_id) \
         WHERE r.tenant_id = $1 AND r.user_id = $2 AND r.role_code = $3 AND r.is_active \
           AND t.status = 'active'",
            &[&principal.tenant, &principal.user, &role],
        )
        .await
        .map_err(unavailable)?
        .ok_or_else(forbidden)?;
    let assigned: Vec<Option<Uuid>> = membership.try_get(0).map_err(unavailable)?;
    Ok((tx, assigned.into_iter().flatten().collect()))
}

#[derive(Deserialize)]
struct ListQuery {
    tenant_id: Option<String>,
    q: Option<String>,
    status: Option<String>,
    limit: Option<i64>,
    offset: Option<i64>,
}

const JOB_ROWS: &str = "
    SELECT jsonb_build_object('job_id', order_id, 'tenant_id', tenant_id, 'branch_id', branch_id,
        'job_code', job_code, 'title', title, 'status', status, 'work_station_code', work_station_cd,
        'hourly_pay_yen', min_pay_rate, 'hourly_pay_max_yen', max_pay_rate,
        'headcount_limit', headcount_limit, 'required_qualifications', required_qual_codes)
    FROM matching_core.job_orders
    WHERE tenant_id = $1 AND branch_id = ANY($2)
        AND ($3::uuid IS NULL OR order_id = $3)
        AND ($4::text IS NULL OR status = $4)
        AND ($5::text IS NULL OR strpos(lower(title || ' ' || job_code), lower($5)) > 0)
    ORDER BY order_id LIMIT $6 OFFSET $7";

const STAFF_ROWS: &str = "
    SELECT jsonb_build_object('staff_id', staff_id, 'tenant_id', tenant_id, 'branch_id', branch_id,
        'staff_code', display_code, 'masked_display_name', masked_name,
        'home_station_code', nearest_station_cd, 'qualifications', verified_qual_codes)
    FROM matching_core.staff_profiles
    WHERE tenant_id = $1 AND branch_id = ANY($2)
        AND ($3::uuid IS NULL OR staff_id = $3)
        AND ($4::text IS NULL OR availability_status = $4)
        AND ($5::text IS NULL OR strpos(lower(display_code), lower($5)) > 0)
    ORDER BY staff_id LIMIT $6 OFFSET $7";

async fn read(
    state: AppState,
    headers: HeaderMap,
    q: ListQuery,
    id: Option<Uuid>,
    sql: &str,
    key: &str,
) -> ApiResult {
    let principal = authorize(&state, &headers, q.tenant_id.as_deref())?;
    let status = q.status.filter(|s| s != "all");
    let limit = q.limit.unwrap_or(50).clamp(1, 200);
    let offset = q.offset.unwrap_or(0).max(0);
    let rows = state
        .horizon_repo
        .with_runtime_client(state.execution_mode, |mut client| async move {
            let (tx, branches) = tenant_transaction(&mut client, &principal).await?;
            let rows = tx
                .query(
                    sql,
                    &[
                        &principal.tenant,
                        &branches,
                        &id,
                        &status,
                        &q.q,
                        &limit,
                        &offset,
                    ],
                )
                .await
                .map_err(unavailable)?;
            tx.commit().await.map_err(unavailable)?;
            Ok::<_, Response>(rows)
        })
        .await
        .map_err(unavailable)??;
    let mut items = rows.into_iter().map(|row| row.get::<_, Value>(0));
    if id.is_some() {
        return items
            .next()
            .map(|item| Json(json!({(key): item})))
            .ok_or_else(resource_not_found);
    }
    Ok(Json(
        json!({(key): items.collect::<Vec<_>>(), "limit": limit, "offset": offset}),
    ))
}

async fn jobs(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<ListQuery>,
) -> ApiResult {
    read(state, headers, q, None, JOB_ROWS, "jobs").await
}

async fn job(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<ListQuery>,
    Path(id): Path<Uuid>,
) -> ApiResult {
    read(state, headers, q, Some(id), JOB_ROWS, "job").await
}

async fn staff(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<ListQuery>,
) -> ApiResult {
    read(state, headers, q, None, STAFF_ROWS, "staff").await
}

async fn staff_member(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<ListQuery>,
    Path(id): Path<Uuid>,
) -> ApiResult {
    read(state, headers, q, Some(id), STAFF_ROWS, "staff").await
}

#[derive(Deserialize)]
struct CandidateQuery {
    tenant_id: Option<String>,
    operator_id: Option<String>,
    limit: Option<i64>,
    include_ineligible: Option<bool>,
    pins: Option<String>,
}

fn candidate_search_window(eligible: i64, requested: Option<i64>) -> Option<(i64, i64)> {
    let limit = requested.unwrap_or(500).clamp(1, 1000);
    (eligible <= MAX_DISPATCH_EDGES).then_some((limit, eligible.min(limit)))
}

async fn job_candidates(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(req): Query<CandidateQuery>,
    Path(job): Path<Uuid>,
) -> ApiResult {
    let principal = authorize_matching_actor(
        &state,
        &headers,
        req.tenant_id.as_deref(),
        req.operator_id.as_deref(),
    )?;
    if req.include_ineligible == Some(true)
        || req.pins.as_ref().is_some_and(|pins| !pins.is_empty())
    {
        return Err(RequestError(
            StatusCode::BAD_REQUEST,
            "PRODUCTION_CANDIDATE_OPTION_UNSUPPORTED",
        )
        .into_response());
    }
    state
        .horizon_repo
        .with_runtime_client(state.execution_mode, |mut client| async move {
            let (tx, branches) = tenant_transaction(&mut client, &principal).await?;
            let tenant = principal.tenant;
            let branch: Uuid = tx
                .query_opt(
                    "SELECT branch_id FROM matching_core.job_orders
                     WHERE tenant_id = $1 AND order_id = $2 AND branch_id = ANY($3) AND status = 'open'",
                    &[&tenant, &job, &branches],
                )
                .await
                .map_err(unavailable)?
                .ok_or_else(resource_not_found)?
                .try_get(0)
                .map_err(unavailable)?;
            let orders = vec![job];
            let eligible: i64 = tx.query_one(
                "SELECT count(*) FROM (
                    SELECT 1 FROM matching_core.eligible_candidate_pairs($1, $2,
                        matching_core.verified_dispatch_order_ids($1, $2, $3))
                    LIMIT $4
                 ) bounded",
                &[&tenant, &branch, &orders, &(MAX_DISPATCH_EDGES + 1)],
            ).await.map_err(unavailable)?.try_get(0).map_err(unavailable)?;
            let (limit, expected) = candidate_search_window(eligible, req.limit).ok_or_else(|| {
                RequestError(StatusCode::UNPROCESSABLE_ENTITY, "CANDIDATE_SEARCH_LIMIT_EXCEEDED")
                    .into_response()
            })?;
            let candidates = if eligible == 0 {
                Vec::new()
            } else {
                let rows = tx.query(
                    "SELECT jsonb_build_object('staff_id', e.staff_id, 'staff_code', s.display_code,
                        'staff_masked_name', s.masked_name, 'score_bp', e.score_bp)
                     FROM (
                        SELECT staff_id, score_bp FROM matching_core.verified_dispatch_edges($1, $2, $3, $4)
                        ORDER BY score_bp DESC, staff_id LIMIT $5
                     ) e
                     JOIN matching_core.staff_profiles s ON s.tenant_id = $1 AND s.branch_id = $2 AND s.staff_id = e.staff_id
                     ORDER BY e.score_bp DESC, e.staff_id",
                    &[&tenant, &branch, &principal.user, &orders, &limit],
                ).await.map_err(unavailable)?;
                if rows.len() as i64 != expected {
                    return Err(unavailable("Scored candidate rows do not match the admitted search"));
                }
                rows.iter().map(|row| row.try_get::<_, Value>(0)).collect::<Result<Vec<_>, _>>().map_err(unavailable)?
            };
            tx.commit().await.map_err(unavailable)?;
            Ok(Json(json!({
                "job": { "job_id": job, "tenant_id": tenant },
                "evaluation_scope": "verified_eligible_only",
                "eligible_count": eligible,
                "limit": limit,
                "candidates": candidates
            })))
        })
        .await
        .map_err(unavailable)?
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EvaluationRequest {
    tenant_id: Option<String>,
    verdict: String,
    reason_code: String,
}

fn evaluation_error(error: tokio_postgres::Error) -> Response {
    let code = error.code();
    if code == Some(&SqlState::NO_DATA_FOUND) {
        resource_not_found()
    } else if code == Some(&SqlState::INVALID_PARAMETER_VALUE) {
        RequestError(StatusCode::BAD_REQUEST, "INVALID_CANDIDATE_EVALUATION").into_response()
    } else if code == Some(&SqlState::UNIQUE_VIOLATION) {
        RequestError(StatusCode::CONFLICT, "CANDIDATE_EVALUATION_CONFLICT").into_response()
    } else {
        unavailable(error)
    }
}

async fn record_evaluation(
    State(state): State<AppState>,
    Path(snapshot): Path<Uuid>,
    headers: HeaderMap,
    Json(req): Json<EvaluationRequest>,
) -> ApiResult {
    let principal = authorize_matching_actor(&state, &headers, req.tenant_id.as_deref(), None)?;
    state
        .horizon_repo
        .with_runtime_client(state.execution_mode, |mut client| async move {
            let (tx, _) = tenant_transaction(&mut client, &principal).await?;
            let receipt: Value = tx
                .query_one(
                    "SELECT matching_core.record_candidate_evaluation($1, $2, $3, $4, $5, $6, $7)",
                    &[
                        &principal.tenant,
                        &snapshot,
                        &principal.user,
                        &principal.generation,
                        &principal.claims.stamp_id,
                        &req.verdict,
                        &req.reason_code,
                    ],
                )
                .await
                .map_err(evaluation_error)?
                .try_get(0)
                .map_err(unavailable)?;
            tx.commit().await.map_err(unavailable)?;
            Ok(Json(receipt))
        })
        .await
        .map_err(unavailable)?
}

#[derive(Deserialize)]
struct AllocationRequest {
    tenant_id: Option<String>,
    operator_id: Option<String>,
    delta_job_id: Option<Uuid>,
}

async fn allocate(
    State(state): State<AppState>,
    Extension(allocation_slot): Extension<Arc<Semaphore>>,
    headers: HeaderMap,
    Json(req): Json<AllocationRequest>,
) -> ApiResult {
    let start = std::time::Instant::now();
    let principal = authorize_matching_actor(
        &state,
        &headers,
        req.tenant_id.as_deref(),
        req.operator_id.as_deref(),
    )?;
    let permit = allocation_slot.try_acquire_owned().map_err(|_| {
        let mut response =
            RequestError(StatusCode::SERVICE_UNAVAILABLE, "ALLOCATION_BUSY").into_response();
        response
            .headers_mut()
            .insert(RETRY_AFTER, HeaderValue::from_static("1"));
        response
    })?;

    let tenant = principal.tenant;
    let operator = principal.user;
    let AllocationGraph {
        jobs,
        job_caps,
        target_index,
        people,
        edges,
    } = state
        .horizon_repo
        .with_runtime_client(state.execution_mode, |client| {
            load_allocation_graph(client, &principal, req.delta_job_id)
        })
        .await
        .map_err(unavailable)??;

    let result = tokio::task::spawn_blocking(move || {
        // A dropped request does not stop a running blocking task.
        let _permit = permit;
        let allocation = try_solve_bipartite_allocation(people.len(), &job_caps, &edges, target_index)
            .map_err(unavailable)?;
        if allocation.candidate_edges != edges.len() {
            return Err(unavailable("Scored edges do not form a complete canonical allocation graph"));
        }
        let mut assignments = Vec::new();
        for pair in allocation.assignments {
            let job = jobs.get(pair.job_idx).ok_or_else(|| unavailable("Allocation returned an unknown job"))?;
            let staff = people.get(pair.staff_idx).ok_or_else(|| unavailable("Allocation returned an unknown staff member"))?;
            assignments.push(json!({
                "component_id": pair.component_id,
                "job_id": job.0, "job_code": job.1, "job_title": job.2,
                "staff_id": staff.0, "staff_code": staff.1, "staff_masked_name": staff.2,
                "final_score": pair.score_bp as f64 / 10_000.0
            }));
        }
        Ok(json!({
            "tenant_id": tenant, "total_jobs": jobs.len(), "candidate_staff": people.len(),
            "feasible_edges": allocation.candidate_edges, "optimality_scope": "all_eligible_candidates",
            "connected_components": allocation.connected_components, "solved_components": allocation.solved_components,
            "assignments": assignments, "total_utility_score": allocation.total_utility_bp as f64 / 10_000.0,
            "elapsed_micros": start.elapsed().as_micros()
        }))
    }).await.map_err(unavailable)??;
    Ok(Json(json!({
        "tenant_id": tenant, "operator_id": operator,
        "solver_pipeline": "verified_dispatch_edges / hybrid RRF + exact MCMF", "result": result
    })))
}

struct AllocationGraph {
    jobs: Vec<(Uuid, String, String)>,
    job_caps: Vec<usize>,
    target_index: Option<usize>,
    people: Vec<(Uuid, String, String)>,
    edges: Vec<BipartiteCandidateEdge>,
}

async fn load_allocation_graph(
    mut client: Client,
    principal: &TenantPrincipal,
    delta_job_id: Option<Uuid>,
) -> Result<AllocationGraph, Response> {
    let (tx, branches) = tenant_transaction(&mut client, principal).await?;
    let tenant = principal.tenant;
    let operator = principal.user;
    let order_rows = tx
        .query(
            "SELECT branch_id, order_id, headcount_limit, job_code, title
         FROM matching_core.job_orders
         WHERE tenant_id = $1 AND branch_id = ANY($2) AND status = 'open'
         ORDER BY order_id LIMIT 1001",
            &[&tenant, &branches],
        )
        .await
        .map_err(unavailable)?;
    let mut orders_by_branch: BTreeMap<Uuid, Vec<Uuid>> = BTreeMap::new();
    let mut job_index = BTreeMap::new();
    let mut jobs = Vec::new();
    let mut job_caps = Vec::new();
    if order_rows.len() > 1000 {
        return Err(graph_limit_exceeded());
    }
    for row in order_rows {
        let order: Uuid = row.get(1);
        orders_by_branch.entry(row.get(0)).or_default().push(order);
        job_index.insert(order, jobs.len());
        job_caps.push(usize::try_from(row.get::<_, i16>(2)).map_err(unavailable)?);
        jobs.push((order, row.get::<_, String>(3), row.get::<_, String>(4)));
    }
    let target_index = delta_job_id
        .map(|id| job_index.get(&id).copied().ok_or_else(resource_not_found))
        .transpose()?;

    let order_ids: Vec<_> = jobs.iter().map(|(id, _, _)| *id).collect();
    let eligible_edges: i64 = tx
        .query_one(
            "WITH verified AS MATERIALIZED (
                SELECT branch_id, matching_core.verified_dispatch_order_ids(
                    $1, branch_id, array_agg(order_id)
                ) AS order_ids
                FROM matching_core.job_orders
                WHERE tenant_id = $1 AND order_id = ANY($2)
                GROUP BY branch_id
             )
             SELECT count(*) FROM (
                 SELECT 1 FROM verified v
                 CROSS JOIN LATERAL matching_core.eligible_candidate_pairs($1, v.branch_id, v.order_ids)
                 LIMIT $3
             ) bounded",
            &[&tenant, &order_ids, &(MAX_DISPATCH_EDGES + 1)],
        )
        .await
        .map_err(unavailable)?
        .get(0);
    if eligible_edges > MAX_DISPATCH_EDGES {
        return Err(graph_limit_exceeded());
    }

    let mut staff_index = BTreeMap::new();
    let mut people = Vec::new();
    let mut edges = Vec::new();
    for (branch, order_ids) in orders_by_branch {
        let limit = eligible_edges + 1 - edges.len() as i64;
        // LIMIT 1 keeps the staff lookup lateral so the planner cannot rerun scoring per profile.
        let rows = tx
            .query(
                "SELECT e.order_id, e.staff_id, e.score_bp, s.display_code, s.masked_name
             FROM (
                 SELECT order_id, staff_id, score_bp
                 FROM matching_core.verified_dispatch_edges($1, $2, $3, $4)
                 ORDER BY order_id, staff_id LIMIT $5
             ) e
             CROSS JOIN LATERAL (
                 SELECT display_code, masked_name FROM matching_core.staff_profiles
                 WHERE tenant_id = $1 AND staff_id = e.staff_id LIMIT 1
             ) s
             ORDER BY e.order_id, e.staff_id",
                &[&tenant, &branch, &operator, &order_ids, &limit],
            )
            .await
            .map_err(unavailable)?;
        if rows.len() as i64 == limit {
            return Err(unavailable(
                "Scored edges exceed the admitted allocation graph",
            ));
        }
        for row in rows {
            let order: Uuid = row.get(0);
            let person: Uuid = row.get(1);
            let staff_idx = *staff_index.entry(person).or_insert_with(|| {
                people.push((person, row.get::<_, String>(3), row.get::<_, String>(4)));
                people.len() - 1
            });
            let Some(&job_idx) = job_index.get(&order) else {
                return Err(unavailable(
                    "Dispatch query returned an order outside the requested snapshot",
                ));
            };
            edges.push(BipartiteCandidateEdge {
                staff_idx,
                job_idx,
                score_bp: row.get(2),
            });
        }
    }
    if edges.len() as i64 != eligible_edges {
        return Err(unavailable(
            "Scored edges do not match the admitted allocation graph",
        ));
    }
    tx.commit().await.map_err(unavailable)?;
    Ok(AllocationGraph {
        jobs,
        job_caps,
        target_index,
        people,
        edges,
    })
}

#[cfg(test)]
#[cfg_attr(coverage_nightly, coverage(off))]
mod tests {
    use super::*;
    use crate::{auth::issue_signed_principal_token, build_app, HorizonDbRepository};
    use axum::{
        body::{to_bytes, Body},
        http::Request,
    };
    use tower::ServiceExt;

    const SECRET: &str = "test-only-production-router-signing-key";
    const TENANT: &str = "11111111-1111-1111-1111-111111111111";
    const ACTOR: &str = "00000000-0000-0000-0000-000000000001";
    const ALLOCATION: &str = "/api/v1/matching/global-mcmf";

    fn app_without_database() -> Router {
        let repo = HorizonDbRepository::with_connection_config(None, "require");
        build_app(AppState::new_production(repo, SECRET).unwrap())
    }

    fn bearer(role: AppRole) -> String {
        let token =
            issue_signed_principal_token(SECRET, ACTOR, TENANT, "shared", role, u64::MAX / 2);
        format!("Bearer {token}")
    }

    async fn error_response(app: &Router, request: Request<Body>, expected: StatusCode) -> Value {
        let path = request.uri().clone();
        let response = app.clone().oneshot(request).await.unwrap();
        let status = response.status();
        assert!(!response.headers().contains_key(RETRY_AFTER), "{path}");
        let body = to_bytes(response.into_body(), 4096).await.unwrap();
        assert_eq!(
            status,
            expected,
            "{path}: {}",
            String::from_utf8_lossy(&body)
        );
        serde_json::from_slice(&body).unwrap()
    }

    #[tokio::test]
    #[ignore = "requires the disposable opt-in production TLS evaluation fixture"]
    async fn production_evaluation_records_one_scoped_verdict_via_tls() {
        const SNAPSHOT: &str = "f8000000-0000-0000-0000-000000000001";
        let url = std::env::var("STAFFMATCH_TEST_DB_URL").expect("set STAFFMATCH_TEST_DB_URL");
        let repo = HorizonDbRepository::with_connection_config(Some(url), "require");
        let app = build_app(AppState::new_production(repo, SECRET).unwrap());
        let token = |actor| {
            issue_signed_principal_token(
                SECRET,
                actor,
                TENANT,
                "shared",
                AppRole::Operator,
                u64::MAX,
            )
        };
        let owner = token("00000000-0000-0000-0000-000000000099");
        let other = token("00000000-0000-0000-0000-000000000095");
        let submit = |snapshot: &str, token: Option<&str>, verdict, reason_code| {
            let mut request = Request::post(format!(
                "/api/v1/matching/evaluation-snapshots/{snapshot}/verdict"
            ))
            .header("content-type", "application/json");
            if let Some(token) = token {
                request = request.header("authorization", format!("Bearer {token}"));
            }
            request
                .body(Body::from(
                    json!({"verdict": verdict, "reason_code": reason_code}).to_string(),
                ))
                .unwrap()
        };
        for (request, status, code) in [
            (
                submit(SNAPSHOT, None, "ACCEPT", "SKILL_FIT"),
                StatusCode::UNAUTHORIZED,
                "AUTH_MISSING_BEARER_TOKEN",
            ),
            (
                submit(SNAPSHOT, Some(&other), "ACCEPT", "SKILL_FIT"),
                StatusCode::NOT_FOUND,
                "RESOURCE_NOT_FOUND",
            ),
            (
                submit(
                    "f8000000-0000-0000-0000-000000000002",
                    Some(&owner),
                    "ACCEPT",
                    "SKILL_FIT",
                ),
                StatusCode::NOT_FOUND,
                "RESOURCE_NOT_FOUND",
            ),
            (
                submit(SNAPSHOT, Some(&owner), "ACCEPT", "UNKNOWN"),
                StatusCode::BAD_REQUEST,
                "INVALID_CANDIDATE_EVALUATION",
            ),
        ] {
            assert_eq!(error_response(&app, request, status).await["error"], code);
        }
        let receipt = error_response(
            &app,
            submit(SNAPSHOT, Some(&owner), "ACCEPT", "SKILL_FIT"),
            StatusCode::OK,
        )
        .await;
        assert_eq!(
            receipt,
            json!({
                "snapshot_id": SNAPSHOT,
                "verdict": "ACCEPT",
                "reason_code": "SKILL_FIT",
                "recorded_at": receipt["recorded_at"].as_str().unwrap()
            })
        );
        assert_eq!(
            error_response(
                &app,
                submit(SNAPSHOT, Some(&owner), "ACCEPT", "SKILL_FIT"),
                StatusCode::OK,
            )
            .await,
            receipt
        );
        assert_eq!(
            error_response(
                &app,
                submit(SNAPSHOT, Some(&owner), "REJECT", "SKILL_FIT"),
                StatusCode::CONFLICT,
            )
            .await,
            json!({"error": "CANDIDATE_EVALUATION_CONFLICT"})
        );
    }

    #[tokio::test]
    #[ignore = "requires the generated Lean search oracle and disposable production TLS fixture"]
    async fn lean4_production_candidate_search_matches_tls_router() {
        #[derive(Debug, Deserialize)]
        struct Case {
            eligible: i64,
            requested: Option<i64>,
            expected: Option<(i64, i64)>,
            route: Option<String>,
        }

        let oracle = std::env::var_os("STAFFMATCH_PRODUCTION_SEARCH_ORACLE_PATH")
            .expect("set STAFFMATCH_PRODUCTION_SEARCH_ORACLE_PATH");
        let cases: Vec<Case> = serde_json::from_slice(&std::fs::read(oracle).unwrap()).unwrap();
        let url = std::env::var("STAFFMATCH_TEST_DB_URL").expect("set STAFFMATCH_TEST_DB_URL");
        let repo = HorizonDbRepository::with_connection_config(Some(url), "require");
        let app = build_app(AppState::new_production(repo, SECRET).unwrap());
        let mut seen = std::collections::HashSet::new();
        let mut route_cases = 0;
        for case in cases {
            assert!(seen.insert((case.eligible, case.requested)));
            assert_eq!(
                candidate_search_window(case.eligible, case.requested),
                case.expected,
                "{case:?}"
            );
            let Some(route) = case.route.as_deref() else {
                continue;
            };
            let (actor, job) = match route {
                "ranked" => (
                    "00000000-0000-0000-0000-000000000095",
                    "d743ec31-5d0e-d886-4585-52f9f7ad5e6d",
                ),
                "prohibited" => (
                    "00000000-0000-0000-0000-000000000099",
                    "cccccccc-0001-0001-0001-000000000003",
                ),
                "oversized" => (
                    "00000000-0000-0000-0000-000000000093",
                    "cccccccc-0001-0001-0001-000000000004",
                ),
                _ => panic!("unexpected oracle route: {route}"),
            };
            let token = issue_signed_principal_token(
                SECRET,
                actor,
                TENANT,
                "shared",
                AppRole::Operator,
                u64::MAX,
            );
            route_cases += 1;
            let filter = case
                .requested
                .map_or_else(String::new, |limit| format!("&limit={limit}"));
            let req = Request::get(format!(
                "/api/v1/jobs/{job}/candidates?tenant_id={TENANT}&operator_id={actor}{filter}"
            ))
            .header("authorization", format!("Bearer {token}"))
            .body(Body::empty())
            .unwrap();
            let Some((limit, count)) = case.expected else {
                let body = error_response(&app, req, StatusCode::UNPROCESSABLE_ENTITY).await;
                assert_eq!(body, json!({"error": "CANDIDATE_SEARCH_LIMIT_EXCEEDED"}));
                continue;
            };
            let response = app.clone().oneshot(req).await.unwrap();
            let status = response.status();
            let bytes = to_bytes(response.into_body(), 1_048_576).await.unwrap();
            assert_eq!(
                status,
                StatusCode::OK,
                "{case:?}: {}",
                String::from_utf8_lossy(&bytes)
            );
            let body: Value = serde_json::from_slice(&bytes).unwrap();
            assert_eq!(body["evaluation_scope"], "verified_eligible_only");
            assert_eq!(body["job"], json!({"job_id": job, "tenant_id": TENANT}));
            assert_eq!(body["limit"], limit);
            assert_eq!(body["eligible_count"], case.eligible);
            let candidates = body["candidates"].as_array().unwrap();
            assert_eq!(candidates.len() as i64, count);
            if route == "ranked" {
                assert_eq!(candidates[0]["staff_code"], "LIMIT-STAFF-25");
                if let Some(next) = candidates.get(1) {
                    assert!(
                        candidates[0]["score_bp"].as_i64().unwrap()
                            > next["score_bp"].as_i64().unwrap()
                    );
                }
            }
            assert!(candidates.windows(2).all(|pair| {
                let a = pair[0]["score_bp"].as_i64().unwrap();
                let b = pair[1]["score_bp"].as_i64().unwrap();
                a > b
                    || (a == b
                        && pair[0]["staff_id"].as_str().unwrap()
                            < pair[1]["staff_id"].as_str().unwrap())
            }));
            assert!(candidates
                .iter()
                .all(|row| row.as_object().unwrap().len() == 4
                    && row["staff_code"]
                        .as_str()
                        .unwrap()
                        .starts_with("LIMIT-STAFF-")));
        }
        assert_eq!(seen.len(), 11);
        assert_eq!(route_cases, 10);

        let actor = "00000000-0000-0000-0000-000000000099";
        let token = issue_signed_principal_token(
            SECRET,
            actor,
            TENANT,
            "shared",
            AppRole::Operator,
            u64::MAX,
        );
        for (job, query, status, code) in [
            (
                "cccccccc-0001-0001-0001-000000000002",
                "",
                StatusCode::NOT_FOUND,
                "RESOURCE_NOT_FOUND",
            ),
            (
                "00000000-0000-0000-0000-000000000000",
                "",
                StatusCode::NOT_FOUND,
                "RESOURCE_NOT_FOUND",
            ),
            (
                "cccccccc-0001-0001-0001-000000000001",
                "?operator_id=00000000-0000-0000-0000-000000000095",
                StatusCode::FORBIDDEN,
                "TENANT_MEMBERSHIP_REQUIRED",
            ),
            (
                "cccccccc-0001-0001-0001-000000000001",
                "?include_ineligible=true",
                StatusCode::BAD_REQUEST,
                "PRODUCTION_CANDIDATE_OPTION_UNSUPPORTED",
            ),
            (
                "cccccccc-0001-0001-0001-000000000001",
                "?pins=aaaaaaaa-0001-0001-0001-000000000001",
                StatusCode::BAD_REQUEST,
                "PRODUCTION_CANDIDATE_OPTION_UNSUPPORTED",
            ),
        ] {
            let request = Request::get(format!("/api/v1/jobs/{job}/candidates{query}"))
                .header("authorization", format!("Bearer {token}"))
                .body(Body::empty())
                .unwrap();
            assert_eq!(
                error_response(&app, request, status).await,
                json!({"error": code})
            );
        }
    }

    #[tokio::test]
    #[ignore = "requires the generated Lean oracle and disposable production TLS fixture"]
    async fn lean4_shared_stamp_generation_matches_tls_router() {
        #[derive(Debug, Deserialize)]
        struct Case {
            tenant: u8,
            shared_stamp: bool,
            legacy: bool,
            generation: i64,
            allowed: bool,
        }

        let oracle = std::env::var_os("STAFFMATCH_STAMP_GENERATION_ORACLE_PATH")
            .expect("set STAFFMATCH_STAMP_GENERATION_ORACLE_PATH");
        let cases: Vec<Case> = serde_json::from_slice(&std::fs::read(oracle).unwrap()).unwrap();
        let url = std::env::var("STAFFMATCH_TEST_DB_URL").expect("set STAFFMATCH_TEST_DB_URL");
        let repo = HorizonDbRepository::with_connection_config(Some(url), "require");
        let app = build_app(AppState::new_production(repo, SECRET).unwrap());
        let mut seen = std::collections::HashSet::new();
        assert_eq!(cases.len(), 24);
        for case in cases {
            assert!(seen.insert((case.tenant, case.shared_stamp, case.legacy, case.generation)));
            let tenant = format!("fb000000-0000-0000-0000-{:012}", case.tenant);
            let actor = "fb000001-0000-0000-0000-000000000001";
            let stamp = if case.shared_stamp {
                "shared"
            } else {
                "dedicated"
            };
            let token = if case.legacy {
                issue_signed_principal_token(
                    SECRET,
                    actor,
                    &tenant,
                    stamp,
                    AppRole::Operator,
                    u64::MAX,
                )
            } else {
                crate::auth::issue_signed_placement_token(
                    SECRET,
                    actor,
                    &tenant,
                    stamp,
                    AppRole::Operator,
                    u64::MAX,
                    case.generation,
                )
                .unwrap()
            };
            let request = Request::get("/api/v1/jobs")
                .header("authorization", format!("Bearer {token}"))
                .header("x-placement-generation", "2")
                .body(Body::empty())
                .unwrap();
            let expected = if case.allowed {
                StatusCode::OK
            } else {
                StatusCode::FORBIDDEN
            };
            let body = error_response(&app, request, expected).await;
            if case.allowed {
                let jobs = body["jobs"].as_array().unwrap();
                assert_eq!(jobs.len(), 1, "{case:?}");
                assert_eq!(jobs[0]["tenant_id"], tenant, "{case:?}");
            } else {
                assert_eq!(body["error"], "TENANT_MEMBERSHIP_REQUIRED", "{case:?}");
            }
            if case.tenant == 2 && case.shared_stamp && (case.legacy || case.generation == 2) {
                let request = Request::post(ALLOCATION)
                    .header("authorization", format!("Bearer {token}"))
                    .header("content-type", "application/json")
                    .body(Body::from("{}"))
                    .unwrap();
                error_response(&app, request, expected).await;
            }
        }
    }

    #[tokio::test]
    #[ignore = "requires the generated routing oracle and both disposable TLS cutover databases"]
    async fn lean4_dedicated_stamp_router_matches_cutover() {
        #[derive(Debug, Deserialize)]
        struct Case {
            database: String,
            tenant: String,
            stamp: String,
            generation: i64,
            allowed: bool,
        }

        let oracle = std::env::var_os("STAFFMATCH_STAMP_ROUTING_ORACLE_PATH")
            .expect("set STAFFMATCH_STAMP_ROUTING_ORACLE_PATH");
        let cases: Vec<Case> = serde_json::from_slice(&std::fs::read(oracle).unwrap()).unwrap();
        let connect = |variable: &str| {
            let url = std::env::var(variable).unwrap_or_else(|_| panic!("set {variable}"));
            let repo = HorizonDbRepository::with_connection_config(Some(url), "require");
            build_app(AppState::new_production(repo, SECRET).unwrap())
        };
        let source = connect("STAFFMATCH_TEST_STAMP_SOURCE_URL");
        let target = connect("STAFFMATCH_TEST_STAMP_TARGET_URL");
        let mut seen = std::collections::HashSet::new();
        let mut admitted = 0;
        for case in cases {
            assert!(seen.insert((
                case.database.clone(),
                case.tenant.clone(),
                case.stamp.clone(),
                case.generation,
            )));
            let app = match case.database.as_str() {
                "source" => &source,
                "target" => &target,
                other => panic!("unexpected oracle database: {other}"),
            };
            let tenant = match case.tenant.as_str() {
                "primary" => TENANT,
                "other" => "fcd20000-0000-0000-0000-000000000003",
                other => panic!("unexpected oracle tenant: {other}"),
            };
            let token = crate::auth::issue_signed_placement_token(
                SECRET,
                ACTOR,
                tenant,
                &case.stamp,
                AppRole::Operator,
                u64::MAX,
                case.generation,
            )
            .unwrap();
            let request = Request::get(format!(
                "/api/v1/jobs/cccccccc-0001-0001-0001-000000000001?tenant_id={tenant}"
            ))
            .header("authorization", format!("Bearer {token}"))
            .body(Body::empty())
            .unwrap();
            let expected = if case.allowed {
                admitted += 1;
                StatusCode::OK
            } else {
                StatusCode::FORBIDDEN
            };
            let body = error_response(app, request, expected).await;
            if case.allowed {
                assert_eq!(body["job"]["tenant_id"], tenant, "{case:?}");
                let title = if case.tenant == "primary" {
                    assert_eq!(case.database, "target");
                    "Stamp fixture target active"
                } else {
                    assert_eq!(case.database, "source");
                    "Synthetic neighbor"
                };
                assert_eq!(body["job"]["title"], title, "{case:?}");
            } else {
                assert_eq!(body["error"], "TENANT_MEMBERSHIP_REQUIRED", "{case:?}");
            }
        }
        assert_eq!(seen.len(), 13);
        assert_eq!(admitted, 2);
    }

    #[tokio::test]
    async fn staff_directory_distinguishes_role_denial_from_database_failure() {
        let app = app_without_database();
        for (role, expected, code) in [
            (None, StatusCode::UNAUTHORIZED, "AUTH_MISSING_BEARER_TOKEN"),
            (
                Some(AppRole::FabricAnalyticsReader),
                StatusCode::FORBIDDEN,
                "AUTH_INSUFFICIENT_ROLE",
            ),
            (
                Some(AppRole::BranchManager),
                StatusCode::SERVICE_UNAVAILABLE,
                "DATABASE_UNAVAILABLE",
            ),
        ] {
            let mut request = Request::get("/api/v1/staff?limit=10&offset=3");
            if let Some(role) = role {
                request = request.header("authorization", bearer(role));
            }
            let response =
                error_response(&app, request.body(Body::empty()).unwrap(), expected).await;
            assert_eq!(response["error"], code);
            if expected == StatusCode::SERVICE_UNAVAILABLE {
                assert_eq!(response, json!({"error": "DATABASE_UNAVAILABLE"}));
            }
        }
    }

    #[tokio::test]
    async fn noncanonical_signed_stamp_is_rejected_before_database_setup() {
        let app = app_without_database();
        let dedicated_stamp_token = issue_signed_principal_token(
            SECRET,
            ACTOR,
            TENANT,
            "stamp-jpe-01",
            AppRole::Operator,
            u64::MAX / 2,
        );
        for (authorization, status, error) in [
            (
                format!("Bearer {dedicated_stamp_token}"),
                StatusCode::FORBIDDEN,
                "TENANT_MEMBERSHIP_REQUIRED",
            ),
            (
                bearer(AppRole::Operator),
                StatusCode::SERVICE_UNAVAILABLE,
                "DATABASE_UNAVAILABLE",
            ),
        ] {
            let read = Request::get(format!("/api/v1/jobs?tenant_id={TENANT}"))
                .header("authorization", &authorization)
                .header("x-stamp-id", "shared")
                .body(Body::empty())
                .unwrap();
            let allocation = Request::post(ALLOCATION)
                .header("authorization", &authorization)
                .header("x-stamp-id", "shared")
                .header("content-type", "application/json")
                .body(Body::from(
                    json!({"tenant_id": TENANT, "operator_id": ACTOR}).to_string(),
                ))
                .unwrap();

            for request in [read, allocation] {
                let response = error_response(&app, request, status).await;
                assert_eq!(response, json!({"error": error}));
            }
        }
    }

    #[tokio::test]
    async fn allocation_enforces_signed_scope_and_releases_its_slot_after_database_error() {
        let app = app_without_database();
        let post = |role, payload: Value| {
            Request::post(ALLOCATION)
                .header("authorization", bearer(role))
                .header("content-type", "application/json")
                .body(Body::from(payload.to_string()))
                .unwrap()
        };

        let other_tenant = json!({"tenant_id": "22222222-2222-2222-2222-222222222222"});
        let response = error_response(
            &app,
            post(AppRole::BranchManager, other_tenant),
            StatusCode::FORBIDDEN,
        )
        .await;
        assert_eq!(response["error"], "AUTH_CROSS_TENANT_SPOOFING_DENIED");

        let scope = json!({"tenant_id": TENANT, "operator_id": ACTOR});
        let response = error_response(
            &app,
            post(AppRole::SecurityAdmin, scope.clone()),
            StatusCode::FORBIDDEN,
        )
        .await;
        assert_eq!(response, json!({"error": "TENANT_MEMBERSHIP_REQUIRED"}));

        for _ in 0..2 {
            let response = error_response(
                &app,
                post(AppRole::BranchManager, scope.clone()),
                StatusCode::SERVICE_UNAVAILABLE,
            )
            .await;
            assert_eq!(response, json!({"error": "DATABASE_UNAVAILABLE"}));
        }
    }

    #[tokio::test]
    async fn signed_requests_reject_malformed_paging_path_and_delta_before_database_access() {
        let app = app_without_database();
        let token = bearer(AppRole::Operator);
        for (request, status) in [
            (
                Request::get("/api/v1/jobs?offset=invalid")
                    .body(Body::empty())
                    .unwrap(),
                StatusCode::BAD_REQUEST,
            ),
            (
                Request::get("/api/v1/staff/not-a-uuid")
                    .body(Body::empty())
                    .unwrap(),
                StatusCode::BAD_REQUEST,
            ),
            (
                Request::post(ALLOCATION)
                    .header("content-type", "application/json")
                    .body(Body::from(r#"{"delta_job_id":"not-a-uuid"}"#))
                    .unwrap(),
                StatusCode::UNPROCESSABLE_ENTITY,
            ),
        ] {
            let mut request = request;
            let path = request.uri().clone();
            request
                .headers_mut()
                .insert("authorization", token.parse().unwrap());
            let response = app.clone().oneshot(request).await.unwrap();
            assert_eq!(response.status(), status, "{path}");
        }
    }
}
