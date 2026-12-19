use super::test_support::{contexts, fixture_binary, FIXTURE};
use super::*;
use serde_json::Value;
use wasmtime::{Module, ResourceLimiter};

const ORACLE_PATH: &str = "STAFFMATCH_WASM_ADMISSION_ORACLE_PATH";

fn failure_name(error: &PluginError) -> &'static str {
    match error {
        PluginError::Engine(_) => "engine",
        PluginError::EpochClock(_) => "epoch_clock",
        PluginError::ArtifactSize => "artifact_size",
        PluginError::DigestMismatch => "digest_mismatch",
        PluginError::InvalidComponent(_) => "invalid_component",
        PluginError::ImportsForbidden => "imports_forbidden",
        PluginError::Execution(_) => "execution",
        PluginError::DeadlineExceeded => "deadline_exceeded",
        PluginError::InputLimit => "input_limit",
        PluginError::InvalidInputScore => "invalid_input_score",
        PluginError::InvalidAdjustment => "invalid_adjustment",
        PluginError::OutputLimit => "output_limit",
        PluginError::GuestRejected => "guest_rejected",
    }
}

fn compare<T>(actual: Result<T, PluginError>, row: &Value, case: &str) -> Option<T> {
    let expected = row["expected"].as_str().unwrap();
    match actual {
        Ok(value) => {
            assert_eq!(expected, "ok", "{case}: unexpectedly accepted");
            Some(value)
        }
        Err(error) => {
            assert_eq!(failure_name(&error), expected, "{case}: {error:?}");
            None
        }
    }
}

fn text(value: &Value) -> String {
    value.as_str().unwrap().to_owned()
}

fn strings(value: &Value) -> Vec<String> {
    value.as_array().unwrap().iter().map(text).collect()
}

fn size(value: &Value) -> usize {
    usize::try_from(value.as_u64().unwrap()).unwrap()
}

fn fixture_deadline() -> Instant {
    Instant::now() + Duration::from_secs(5)
}

fn check_artifacts(host: &PluginHost, rows: &[Value], binary: &[u8]) {
    let (with_import, _) = fixture_binary(&FIXTURE.replace(
        ";; additional imports",
        r#"(import "unused-host-function" (func))"#,
    ));
    let (import_without_hooks, _) =
        fixture_binary(r#"(component (import "unused-host-function" (func)))"#);
    let (without_scoring, _) = fixture_binary(&FIXTURE.replace(
        r#"(export "staffmatch:extensibility/scoring-hook@1.0.0" (instance $scoring))"#,
        "",
    ));
    let (without_compliance, _) = fixture_binary(&FIXTURE.replace(
        r#"(export "staffmatch:extensibility/compliance-hook@1.0.0" (instance $compliance))"#,
        "",
    ));
    // Isolate the missing typed-binding failure from failure to compile a binary.
    for artifact in [&without_scoring, &without_compliance] {
        Component::from_binary(&host.engine, artifact).unwrap();
    }
    for (index, row) in rows.iter().enumerate() {
        let artifact = row["artifact"].as_str().unwrap();
        let ordinary_data;
        let bytes = match artifact {
            "fixture" => binary,
            "with_import" => &with_import,
            "import_without_hooks" => &import_without_hooks,
            "without_scoring" => &without_scoring,
            "without_compliance" => &without_compliance,
            "ordinary_data" => {
                ordinary_data = vec![b'x'; size(&row["size"])];
                &ordinary_data
            }
            other => panic!("unknown artifact fixture {other}"),
        };
        let mut digest: [u8; 32] = Sha256::digest(bytes).into();
        if !row["pinned"].as_bool().unwrap() {
            digest[0] ^= 1;
        }
        compare(
            host.load(bytes, digest),
            row,
            &format!("artifact {index} ({artifact})"),
        );
    }
}

fn check_inputs(plugin: &CompiledPlugin, rows: &[Value]) {
    for (index, row) in rows.iter().enumerate() {
        let (mut candidate, mut job) = contexts();
        candidate.skill_score = f64::from_bits(row["skill_score_bits"].as_u64().unwrap());
        candidate.shift_preference_match =
            f64::from_bits(row["shift_preference_bits"].as_u64().unwrap());
        candidate.staff_id = text(&row["staff_id"]);
        job.job_id = text(&row["job_id"]);
        job.category_code = text(&row["category_code"]);
        candidate.certifications = strings(&row["certifications"]);
        job.required_certifications = strings(&row["required_certifications"]);
        compare(
            plugin.score_before(&candidate, &job, fixture_deadline()),
            row,
            &format!("scoring input {index}"),
        );
        compare(
            plugin.validate_assignment_before(&candidate, &job, fixture_deadline()),
            row,
            &format!("compliance input {index}"),
        );
    }
}

fn check_outputs(scores: &[Value], compliance: &[Value]) {
    for (index, row) in scores.iter().enumerate() {
        let result = if let Some(error) = row["guest_error"].as_str() {
            Err(error.to_owned())
        } else {
            Ok(ScoreAdjustment {
                delta: f64::from_bits(row["delta_bits"].as_u64().unwrap()),
                reason_code: text(&row["reason_code"]),
                explanation: text(&row["explanation"]),
            })
        };
        if let Some(score) = compare(check_score_output(result), row, &format!("score {index}")) {
            assert_eq!(
                Some(score.delta.to_bits()),
                row["expected_delta_bits"].as_u64()
            );
            assert_eq!(score.reason_code, row["reason_code"].as_str().unwrap());
            assert_eq!(score.explanation, row["explanation"].as_str().unwrap());
        }
    }
    for (index, row) in compliance.iter().enumerate() {
        let violations = row["violations"].as_array().unwrap();
        let lifted = violations
            .iter()
            .map(|record| ValidationViolation {
                rule_code: text(&record[0]),
                severity: text(&record[1]),
                message: text(&record[2]),
            })
            .collect();
        if let Some(checked) = compare(
            check_compliance_output(lifted),
            row,
            &format!("compliance {index}"),
        ) {
            assert_eq!(checked.len(), violations.len());
            for (actual, expected) in checked.iter().zip(violations) {
                assert_eq!(actual.rule_code, expected[0].as_str().unwrap());
                assert_eq!(actual.severity, expected[1].as_str().unwrap());
                assert_eq!(actual.message, expected[2].as_str().unwrap());
            }
        }
    }
}

fn check_resources(host: &PluginHost, plugin: &CompiledPlugin, config: &Value, rows: &[Value]) {
    // Instantiation itself can already consume fuel.
    let mut store = plugin.fresh_store(fixture_deadline()).unwrap();
    assert_eq!(
        store.get_fuel().unwrap(),
        config["fuel_per_call"].as_u64().unwrap()
    );
    let limits = store.data_mut();
    assert_eq!(limits.memories(), size(&config["memories"]));
    assert_eq!(limits.instances(), size(&config["instances"]));
    assert_eq!(limits.tables(), size(&config["tables"]));
    assert_eq!(MAX_WASM_STACK_BYTES, size(&config["stack_bytes"]));
    assert_eq!(
        HOOK_TIME_BUDGET.as_millis(),
        size(&config["time_budget_ms"]) as u128
    );
    assert_eq!(
        EPOCH_TICK.as_millis(),
        size(&config["epoch_tick_ms"]) as u128
    );

    // These inert modules probe the actual configuration, not the typed WIT binding.
    for (feature, source) in [
        ("memory64", "(module (memory i64 1))"),
        ("multi_memory", "(module (memory 1) (memory 1))"),
    ] {
        let binary = wat::parse_str(source).unwrap();
        assert_eq!(
            Module::from_binary(&host.engine, &binary).is_ok(),
            config[feature].as_bool().unwrap(),
            "{feature} configuration",
        );
    }
    for (index, row) in rows.iter().enumerate() {
        let desired = size(&row["desired"]);
        let maximum = (!row["maximum"].is_null()).then(|| size(&row["maximum"]));
        let actual = if row["memory"].as_bool().unwrap() {
            limits.memory_growing(0, desired, maximum)
        } else {
            limits.table_growing(0, desired, maximum)
        };
        match actual {
            Ok(true) => assert_eq!(row["expected"], "ok", "growth {index}"),
            Ok(false) => {
                assert_eq!(config["trap_on_grow_failure"], false, "growth {index}");
                assert_eq!(row["expected"], "execution", "growth {index}");
            }
            Err(error) => {
                assert_eq!(config["trap_on_grow_failure"], true, "growth {index}");
                compare::<()>(Err(execution_error(error)), row, &format!("growth {index}"));
            }
        }
    }
}

fn check_finish(rows: &[Value]) {
    for (index, row) in rows.iter().enumerate() {
        let now = Instant::now();
        let deadline = match size(&row["now"]).cmp(&size(&row["deadline"])) {
            std::cmp::Ordering::Less => now + Duration::from_secs(5),
            std::cmp::Ordering::Equal => now,
            std::cmp::Ordering::Greater => now - Duration::from_secs(1),
        };
        assert_eq!(
            deadline_reached(now, deadline),
            row["epoch_interrupt"].as_bool().unwrap()
        );
        let result = if row["success"].as_bool().unwrap() {
            Ok("fixture result")
        } else {
            Err(PluginError::GuestRejected)
        };
        if let Some(value) = compare(
            reject_late_success(result, deadline),
            row,
            &format!("post-call check {index}"),
        ) {
            assert_eq!(value, "fixture result");
        }
    }
}

#[test]
fn matches_lean_host_admission_oracle() {
    let Some(path) = std::env::var_os(ORACLE_PATH) else {
        assert!(
            std::env::var_os("STAFFMATCH_REQUIRE_LEAN_ORACLES").is_none(),
            "{ORACLE_PATH} is required"
        );
        return;
    };
    let oracle: Value =
        serde_json::from_str(&std::fs::read_to_string(path).expect("read Wasm admission oracle"))
            .expect("parse Wasm admission oracle");
    assert_eq!(oracle["schema_version"], 1);
    let groups = [
        ("artifacts", 18),
        ("inputs", 47),
        ("scores", 27),
        ("compliance", 14),
        ("growth", 18),
        ("finish", 6),
    ];
    let rows = |key: &str| oracle[key].as_array().unwrap();
    for (key, count) in groups {
        assert_eq!(rows(key).len(), count, "{key} vector count");
    }
    assert_eq!(
        size(&oracle["case_count"]),
        groups.iter().map(|(_, count)| count).sum::<usize>()
    );

    let host = PluginHost::new().unwrap();
    let (binary, digest) = fixture_binary(FIXTURE);
    check_artifacts(&host, rows("artifacts"), &binary);
    let plugin = host.load(&binary, digest).unwrap();
    check_inputs(&plugin, rows("inputs"));
    check_outputs(rows("scores"), rows("compliance"));
    check_resources(&host, &plugin, &oracle["resources"], rows("growth"));
    check_finish(rows("finish"));
}
