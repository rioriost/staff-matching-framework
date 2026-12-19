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

async fn get(app: &Router, path: &str) -> Value {
    send(
        app,
        Request::get(path).body(Body::empty()).unwrap(),
        StatusCode::OK,
    )
    .await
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

const TENANTS: &str = "/api/v1/saas/tenants";
const INTRODUCTIONS: &str = "/api/v1/introductions";

fn demo_admin(mut request: Request<Body>) -> Request<Body> {
    request
        .headers_mut()
        .insert("x-operator-role", "SecurityAdmin".parse().unwrap());
    request
}

fn tenant_registration(slug: &str, display_name: &str) -> Request<Body> {
    post(
        TENANTS,
        json!({
            "tenant_slug": slug, "display_name": display_name,
            "isolation_mode": "SharedPoolRls", "tier": "Enterprise",
            "enabled_plugins": ["nursing-night-shift-bonus"]
        }),
    )
}

#[tokio::test]
async fn tenant_registry_validates_names_before_writing_and_preserves_explicit_plugins() {
    let app = build_app(AppState::new_seeded());
    let initial = get(&app, TENANTS).await;
    let too_long = "a".repeat(49);
    for (slug, name) in [
        ("valid-slug", " \n "),
        (" \t ", "Name"),
        (too_long.as_str(), "Name"),
        ("-leading", "Name"),
        ("trailing-", "Name"),
        ("Not-lowercase", "Name"),
    ] {
        let response = send(
            &app,
            demo_admin(tenant_registration(slug, name)),
            StatusCode::UNPROCESSABLE_ENTITY,
        )
        .await;
        assert_eq!(
            response["error"], "INVALID_DEMO_TENANT",
            "{slug:?}/{name:?}"
        );
    }
    let error = send(
        &app,
        tenant_registration("operator-create", "Name"),
        StatusCode::FORBIDDEN,
    )
    .await;
    assert_eq!(error["error"], "AUTH_INSUFFICIENT_ROLE");
    assert_eq!(get(&app, TENANTS).await, initial);

    let max_length = format!("a-{}", "7".repeat(46));
    let created = send(
        &app,
        demo_admin(tenant_registration(&format!(" {max_length} "), " Name ")),
        StatusCode::CREATED,
    )
    .await;
    let tenant = &created["tenant"];
    assert_eq!(tenant["tenant_slug"], max_length);
    assert_eq!(tenant["display_name"], "Name");
    assert_eq!(
        tenant["enabled_plugins"],
        json!(["nursing-night-shift-bonus"])
    );
    let mut expected = initial["tenants"].as_array().unwrap().clone();
    expected.push(tenant.clone());
    assert_eq!(get(&app, TENANTS).await["tenants"], json!(expected));
}

#[tokio::test]
async fn tenant_registry_reserves_fixture_slugs_and_deletes_by_id_before_slug() {
    let app = build_app(AppState::new_seeded());
    let initial = get(&app, TENANTS).await;
    let delete = |id: &str, status| {
        send(
            &app,
            demo_admin(
                Request::delete(format!("{TENANTS}/{id}"))
                    .body(Body::empty())
                    .unwrap(),
            ),
            status,
        )
    };
    let fixture_id = seed_data::TENANT_1_ID;
    let fixture_slug = "tokyo-staffing";
    let collision = send(
        &app,
        demo_admin(tenant_registration(" tokyo-staffing ", "Replacement")),
        StatusCode::CONFLICT,
    )
    .await;
    assert_eq!(collision["error"], "DEMO_TENANT_SLUG_EXISTS");
    assert_eq!(get(&app, TENANTS).await, initial);

    let created = send(
        &app,
        demo_admin(tenant_registration(fixture_id, "ID-shaped slug")),
        StatusCode::CREATED,
    )
    .await;
    let added_id = created["tenant"]["tenant_id"].as_str().unwrap();
    assert_ne!(added_id, fixture_id);
    for key in [fixture_id, fixture_slug] {
        assert_eq!(
            delete(key, StatusCode::CONFLICT).await,
            json!({"deleted": false, "error": "DEMO_FIXTURE_CANNOT_BE_REMOVED"})
        );
    }
    assert!(get(&app, TENANTS).await["tenants"]
        .as_array()
        .unwrap()
        .contains(&created["tenant"]));
    assert_eq!(
        delete(added_id, StatusCode::OK).await,
        json!({"deleted": true, "tenant_id": added_id, "scope": "demo_registry"})
    );
    assert_eq!(
        delete(added_id, StatusCode::NOT_FOUND).await,
        json!({"deleted": false, "error": "DEMO_TENANT_NOT_FOUND"})
    );
    assert_eq!(get(&app, TENANTS).await, initial);
}

#[tokio::test]
async fn introduction_rejects_missing_staff_but_can_cancel_after_staff_disappears() {
    let state = AppState::new_seeded();
    let app = build_app(state.clone());
    let register = |staff_id: &str, status| {
        send(
            &app,
            post(
                INTRODUCTIONS,
                json!({"job_id": "job-3001", "staff_id": staff_id}),
            ),
            status,
        )
    };
    let initial = get(&app, INTRODUCTIONS).await;
    for staff_id in ["stf-missing", "stf-2001"] {
        let error = register(staff_id, StatusCode::NOT_FOUND).await;
        assert_eq!(error["error"], "Staff profile not found in caller tenant");
    }
    assert_eq!(get(&app, INTRODUCTIONS).await, initial);

    let created = register("stf-1001", StatusCode::CREATED).await;
    let record = &created["introduction"];
    let path = format!(
        "{INTRODUCTIONS}/{}/action",
        record["intro_id"].as_str().unwrap()
    );
    let act = |action: &str, status| {
        send(
            &app,
            post(&path, json!({"action": action, "note": action})),
            status,
        )
    };
    state
        .staff
        .write()
        .unwrap()
        .retain(|s| s.staff_id != "stf-1001");

    let rejected = act("request_consent", StatusCode::UNPROCESSABLE_ENTITY).await;
    assert_eq!(rejected["error"], "INTRODUCTION_PAIR_INELIGIBLE");
    let search = &format!("{INTRODUCTIONS}?job_id=job-3001&staff_id=stf-1001");
    assert_eq!(get(&app, search).await["introductions"], json!([record]));

    let result = act("cancel", StatusCode::OK).await;
    let cancelled = &result["introduction"];
    assert_eq!(cancelled["intro_id"], record["intro_id"]);
    assert_eq!(cancelled["status"], "cancelled");
    assert_eq!(cancelled["candidate_consent"], false);
    assert_eq!(cancelled["note"], "cancel");
    for action in ["cancel", "request_consent"] {
        let error = act(action, StatusCode::CONFLICT).await;
        assert_eq!(error["error"], "INTRODUCTION_TRANSITION_CONFLICT");
    }
    assert_eq!(get(&app, search).await["introductions"], json!([cancelled]));
}

#[tokio::test]
async fn interview_rechecks_current_job_type_and_placement_keeps_agreed_terms() {
    let state = AppState::new_seeded();
    let app = build_app(state.clone());
    let path = "/api/v1/introductions/intro-5001/action";
    let set_job_type = |business_type: &str| {
        state
            .jobs
            .write()
            .unwrap()
            .iter_mut()
            .find(|job| job.job_id == "job-3003")
            .unwrap()
            .business_type = business_type.into();
    };
    let initial = get(&app, INTRODUCTIONS).await;
    let before = &initial["introductions"][0];
    assert_eq!(before["status"], "consented");
    let interview = json!({
        "action": "propose_interview",
        "proposed_slots": ["2026-04-25 14:00", "2026-04-28 11:00"],
        "confirmed_slot": "2026-04-28 11:00"
    });
    set_job_type("dispatch");
    let rejected = send(
        &app,
        post(path, interview.clone()),
        StatusCode::UNPROCESSABLE_ENTITY,
    )
    .await;
    assert_eq!(rejected["error"], "INTRODUCTION_PAIR_INELIGIBLE");
    assert_eq!(get(&app, INTRODUCTIONS).await, initial);

    set_job_type("placement");
    let scheduled = send(&app, post(path, interview.clone()), StatusCode::OK).await;
    assert_eq!(scheduled["introduction"]["status"], "interview_scheduled");
    assert_eq!(
        scheduled["introduction"]["proposed_slots"],
        interview["proposed_slots"]
    );
    assert_eq!(
        scheduled["introduction"]["confirmed_slot"],
        interview["confirmed_slot"]
    );
    let confirm = json!({"action": "confirm_placement", "agreed_start_date": "2026-05-12"});
    let result = send(&app, post(path, confirm.clone()), StatusCode::OK).await;
    let placed = &result["introduction"];
    assert_eq!(placed["status"], "placed");
    assert_eq!(placed["candidate_consent"], true);
    assert_eq!(placed["agreed_start_date"], "2026-05-12");
    assert_eq!(
        placed["agreed_hourly_pay_yen"],
        before["agreed_hourly_pay_yen"]
    );
    assert_eq!(placed["confirmed_slot"], interview["confirmed_slot"]);

    let retried = send(&app, post(path, confirm), StatusCode::CONFLICT).await;
    assert_eq!(retried["error"], "INTRODUCTION_TRANSITION_CONFLICT");
    let duplicate = send(
        &app,
        post(
            INTRODUCTIONS,
            json!({"job_id": "job-3003", "staff_id": "stf-1004", "note": "reopen"}),
        ),
        StatusCode::OK,
    )
    .await;
    assert_eq!(duplicate, json!({"created": false, "introduction": placed}));
    assert_eq!(
        get(&app, INTRODUCTIONS).await["introductions"],
        json!([placed])
    );
}

fn query_term(value: &str) -> String {
    use std::fmt::Write;
    let mut escaped = String::new();
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || byte == b'-' {
            escaped.push(char::from(byte));
        } else {
            write!(escaped, "%{byte:02X}").unwrap();
        }
    }
    escaped
}

fn sorted_ids<'a>(rows: &'a Value, field: &str) -> Vec<&'a str> {
    let mut ids: Vec<_> = rows
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row[field].as_str().unwrap())
        .collect();
    ids.sort_unstable();
    ids
}

#[tokio::test]
async fn staff_search_combines_occupation_and_keyword_without_leaking_other_tenants() {
    let state = AppState::new_seeded();
    state
        .staff
        .write()
        .unwrap()
        .retain(|s| matches!(s.staff_id.as_str(), "stf-1001" | "stf-1002" | "stf-2001"));
    let app = build_app(state);
    for (occupation, keyword, expected) in [
        ("", "", &["stf-1001", "stf-1002"][..]),
        (" All ", "新宿", &["stf-1001"]),
        (" IsCo-2522 ", " rust production specialist ", &["stf-1001"]),
        ("horizondb", "stf-tyo-1001", &["stf-1001"]),
        ("", "彩香", &["stf-1002"]),
        ("", "rEaCt", &["stf-1002"]),
        ("", "桜丘エリア", &["stf-1002"]),
        ("isco-2522", "react", &[]),
    ] {
        let result = get(
            &app,
            &format!(
                "/api/v1/staff?occupation={}&q={}",
                query_term(occupation),
                query_term(keyword)
            ),
        )
        .await;
        assert_eq!(
            sorted_ids(&result["staff"], "staff_id"),
            expected,
            "{occupation}/{keyword}"
        );
        let summaries = result["pii_summaries"].as_object().unwrap();
        assert_eq!(summaries.len(), expected.len());
        assert!(expected.iter().all(|id| summaries.contains_key(*id)));
    }
}

#[tokio::test]
async fn job_search_matches_fixture_metadata_and_keeps_unfiltered_tenant_facets() {
    let state = AppState::new_seeded();
    state.jobs.write().unwrap().retain(|j| {
        matches!(
            j.job_id.as_str(),
            "job-3001" | "job-3002" | "job-3003" | "job-3004-prohibited" | "job-4001"
        )
    });
    let app = build_app(state);
    for (keyword, expected) in [
        (" メトロポリタン ", &["job-3001"][..]),
        ("job-tyo-3002", &["job-3002"]),
        ("oneLake", &["job-3002"]),
        ("渋谷", &["job-3002"]),
        ("営業事務", &["job-3003"]),
        ("大手町", &["job-3003"]),
        ("toeic", &["job-3003"]),
        ("job-med-4001", &[]),
    ] {
        let result = get(&app, &format!("/api/v1/jobs?q={}", query_term(keyword))).await;
        assert_eq!(sorted_ids(&result["jobs"], "job_id"), expected, "{keyword}");
        assert_eq!(result["total_matching"], expected.len());
    }
    for (occupation, filters, expected) in [
        (
            "IsCo-2512",
            "business_type=DisPatch&status=OPEN",
            &["job-3001", "job-3002"][..],
        ),
        (
            "all",
            "business_type=All&status=closed",
            &["job-3004-prohibited"],
        ),
        (
            "営業事務",
            "business_type=placement&status=all",
            &["job-3003"],
        ),
        ("ISCO-2512", "business_type=placement&status=open", &[]),
    ] {
        let result = get(
            &app,
            &format!(
                "/api/v1/jobs?occupation={}&{filters}",
                query_term(occupation)
            ),
        )
        .await;
        assert_eq!(
            sorted_ids(&result["jobs"], "job_id"),
            expected,
            "{occupation}/{filters}"
        );
        assert_eq!(result["total_matching"], expected.len());
        assert_eq!(
            sorted_ids(&result["available_occupations"], "isco_code"),
            ["ISCO-2512", "ISCO-4110", "ISCO-9313"]
        );
    }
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
