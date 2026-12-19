use super::{auth, build_app, seed_data, AppState, HorizonDbRepository, RepositoryReadiness};
use axum::{
    body::{to_bytes, Body},
    http::{header::AUTHORIZATION, Request, StatusCode},
    Router,
};
use serde_json::{json, Value};
use staff_matching_domain::AppRole;
use tower::ServiceExt;

fn post(path: &str, payload: Value) -> Request<Body> {
    Request::post(path)
        .header("content-type", "application/json")
        .body(Body::from(payload.to_string()))
        .unwrap()
}

async fn send(app: &Router, request: Request<Body>, expected: StatusCode) -> Value {
    let path = request.uri().clone();
    let response = app.clone().oneshot(request).await.unwrap();
    let status = response.status();
    let body = to_bytes(response.into_body(), 128 * 1024).await.unwrap();
    assert_eq!(
        status,
        expected,
        "{path}: {}",
        String::from_utf8_lossy(&body)
    );
    serde_json::from_slice(&body).unwrap()
}

#[tokio::test]
async fn candidate_limit_applies_when_no_pinned_candidate_can_be_assigned() {
    let state = AppState::new_seeded();
    state
        .jobs
        .write()
        .unwrap()
        .retain(|j| j.job_id == "job-3001");
    state.staff.write().unwrap().retain(|s| {
        matches!(
            s.staff_id.as_str(),
            "stf-1001" | "stf-1002" | "stf-1005-conflict"
        )
    });
    let app = build_app(state.clone());
    let candidates = |include_ineligible| {
        send(
            &app,
            Request::get(format!(
                "/api/v1/jobs/job-3001/candidates?limit=1&include_ineligible={include_ineligible}&pins=stf-1001,stf-1002,stf-1005-conflict"
            ))
            .body(Body::empty())
            .unwrap(),
            StatusCode::OK,
        )
    };

    let with_capacity = candidates(false).await;
    let rows = with_capacity["candidates"].as_array().unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["pinned"], true);
    assert_eq!(rows[0]["recommended"], true);
    assert_eq!(
        with_capacity["global_mcmf_summary"]["total_assigned_pairs"],
        2
    );

    state.jobs.write().unwrap()[0].headcount_limit = 0;
    let with_ineligible = candidates(true).await;
    let rows = with_ineligible["candidates"].as_array().unwrap();
    assert_eq!(rows.len(), 1);
    for flag in ["eligible", "recommended", "pinned"] {
        assert_eq!(rows[0][flag], false);
    }
    assert_eq!(with_ineligible["summary"]["total_evaluated"], 3);
    assert_eq!(with_ineligible["summary"]["ineligible_count"], 3);
    assert_eq!(with_ineligible["summary"]["recommended_count"], 0);
    assert_eq!(
        with_ineligible["global_mcmf_summary"]["total_assigned_pairs"],
        0
    );

    let eligible_only = candidates(false).await;
    assert_eq!(eligible_only["candidates"], json!([]));
    assert_eq!(eligible_only["summary"], with_ineligible["summary"]);
}

#[tokio::test]
async fn introduction_reads_and_writes_remain_bound_to_the_signed_tenant() {
    let state = AppState::new_seeded();
    let app = build_app(state.clone());
    let as_tenant = |tenant, mut request: Request<Body>| {
        let token = auth::issue_signed_principal_token(
            &state.auth_secret,
            "demo-operator",
            tenant,
            "shared",
            AppRole::Operator,
            u64::MAX / 2,
        );
        request
            .headers_mut()
            .insert(AUTHORIZATION, format!("Bearer {token}").parse().unwrap());
        request
    };
    let list = |tenant| {
        send(
            &app,
            as_tenant(
                tenant,
                Request::get("/api/v1/introductions?tenant_id=all")
                    .body(Body::empty())
                    .unwrap(),
            ),
            StatusCode::OK,
        )
    };
    let tenant_1 = seed_data::TENANT_1_ID;
    let tenant_2 = seed_data::TENANT_2_ID;
    let path = "/api/v1/introductions";
    let pair = json!({"job_id": "job-4001", "staff_id": "stf-2001"});
    let created = send(
        &app,
        as_tenant(tenant_2, post(path, pair.clone())),
        StatusCode::CREATED,
    )
    .await;
    let record = &created["introduction"];
    assert_eq!(record["tenant_id"], tenant_2);
    assert_eq!(record["status"], "shortlisted");
    let before = list(tenant_2).await;
    let rows = before["introductions"].as_array().unwrap();
    assert!(rows.contains(record));
    assert!(rows.iter().all(|row| row["tenant_id"] == tenant_2));

    let tenant_1_list = list(tenant_1).await;
    let rows = tenant_1_list["introductions"].as_array().unwrap();
    assert!(!rows.is_empty());
    assert!(rows.iter().all(|row| row["tenant_id"] == tenant_1));

    send(
        &app,
        as_tenant(tenant_1, post(path, pair.clone())),
        StatusCode::NOT_FOUND,
    )
    .await;
    let mut spoofed = pair;
    spoofed["tenant_id"] = json!(tenant_2);
    let error = send(
        &app,
        as_tenant(tenant_1, post(path, spoofed)),
        StatusCode::FORBIDDEN,
    )
    .await;
    assert_eq!(error["error"], "AUTH_CROSS_TENANT_SPOOFING_DENIED");

    let id = record["intro_id"].as_str().unwrap();
    let error = send(
        &app,
        as_tenant(
            tenant_1,
            post(&format!("{path}/{id}/action"), json!({"action": "cancel"})),
        ),
        StatusCode::NOT_FOUND,
    )
    .await;
    assert_eq!(error["error"], "Introduction record not found");
    assert_eq!(list(tenant_2).await, before);
    assert_eq!(list(tenant_1).await, tenant_1_list);
}

#[tokio::test]
async fn ambiguous_or_stale_proposals_do_not_train_feedback() {
    let state = AppState::new_seeded();
    let app = build_app(state.clone());
    {
        let mut staff = state.staff.write().unwrap();
        let mut duplicate = staff
            .iter()
            .find(|s| s.staff_id == "stf-1001")
            .unwrap()
            .clone();
        duplicate.staff_id = "conflicting-staff-id".into();
        staff.push(duplicate);
    }
    let set_job_status = |status: &str| {
        state
            .jobs
            .write()
            .unwrap()
            .iter_mut()
            .find(|j| j.job_id == "job-3001")
            .unwrap()
            .status = status.into();
    };
    let snapshot = || {
        json!({
            "weights": &*state.operator_weights.read().unwrap(),
            "history": &*state.feedback_history.read().unwrap(),
        })
    };
    let submit = |payload, status| send(&app, post("/api/v1/matching/feedback", payload), status);
    let proposal = json!({"proposal_id": "prop-JOB-TYO-3001-STF-TYO-1001", "verdict": "ACCEPT"});
    let before = snapshot();
    let error = submit(proposal.clone(), StatusCode::NOT_FOUND).await;
    assert_eq!(error["error"], "MATCH_PROPOSAL_NOT_FOUND");
    assert_eq!(snapshot(), before);

    let mut identified = proposal;
    identified["job_id"] = json!("job-3001");
    identified["staff_id"] = json!("stf-1001");
    set_job_status("closed");
    let error = submit(identified.clone(), StatusCode::NOT_FOUND).await;
    assert_eq!(error["error"], "MATCH_PROPOSAL_NOT_FOUND");
    assert_eq!(snapshot(), before);

    set_job_status("open");
    let accepted = submit(identified, StatusCode::OK).await;
    assert_eq!(accepted["feedback_entry"]["staff_id"], "stf-1001");
    assert_eq!(accepted["feedback_entry"]["job_id"], "job-3001");
    let after = snapshot();
    let history = after["history"].as_array().unwrap();
    assert_eq!(history[0], accepted["feedback_entry"]);
    assert_eq!(&history[1..], before["history"].as_array().unwrap());
}

#[tokio::test]
async fn demo_remains_ready_without_claiming_a_working_database() {
    let mut state = AppState::new_seeded();
    state.horizon_repo = HorizonDbRepository::with_connection_config(
        Some("not-a-postgres-config".into()),
        "require",
    );
    let app = build_app(state);
    let get = |path: &str| {
        send(
            &app,
            Request::get(path).body(Body::empty()).unwrap(),
            StatusCode::OK,
        )
    };
    let ready: RepositoryReadiness = serde_json::from_value(get("/api/v1/readyz").await).unwrap();
    assert_eq!(ready.execution_mode, auth::ExecutionMode::Demo);
    assert_eq!(ready.backend_kind, "DemoInMemoryDataset");
    assert!(ready.ready && ready.demo_fallback_active);
    assert!(!ready.db_connected && !ready.schemas_verified);
    assert!(ready.wire_status.starts_with("DEMO_IN_MEMORY_MODE"));
    assert!(ready.error.is_some());

    let result = get("/api/v1/staff/stf-1001").await;
    assert_eq!(result["staff"]["staff_id"], "stf-1001");
    assert_eq!(result["tenant_id"], seed_data::TENANT_1_ID);
}
