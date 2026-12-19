use sha2::{Digest, Sha256};
use staff_matching_wasm_plugin_host::{CandidateContext, JobOrderContext, PluginError, PluginHost};
use wasmtime::Trap;

const FIXTURE: &str = include_str!("fixtures/tenant-extension.wat");

fn fixture_binary(source: &str) -> (Vec<u8>, [u8; 32]) {
    let binary = wat::parse_str(source).expect("valid fixture WAT");
    let digest = Sha256::digest(&binary).into();
    (binary, digest)
}

fn contexts() -> (CandidateContext, JobOrderContext) {
    (
        CandidateContext {
            staff_id: "staff-fixture".into(),
            skill_score: 0.75,
            commute_minutes: 22,
            hourly_wage_expectation: 1600,
            certifications: vec!["first-aid".into(), "training".into()],
            shift_preference_match: 0.5,
        },
        JobOrderContext {
            job_id: "job-fixture".into(),
            category_code: "warehouse".into(),
            offered_hourly_wage: 1800,
            required_certifications: vec!["license".into()],
            hazard_level: 2,
            night_shift_required: true,
        },
    )
}

#[test]
fn calls_real_component_hooks_and_lifts_results() {
    let (binary, digest) = fixture_binary(FIXTURE);
    let plugin = PluginHost::new().unwrap().load(&binary, digest).unwrap();
    let (candidate, job) = contexts();

    let score = plugin.score(&candidate, &job).unwrap();
    assert_eq!(score.delta, 0.15);
    assert_eq!(score.reason_code, "bonus");
    assert_eq!(score.explanation, "fixture score above the cap");
    assert_eq!(
        plugin.score(&candidate, &job).unwrap().delta,
        score.delta,
        "a scoring call must not reuse the previous instance"
    );

    let violations = plugin.validate_assignment(&candidate, &job).unwrap();
    let lifted: Vec<_> = violations
        .iter()
        .map(|violation| {
            (
                violation.rule_code.as_str(),
                violation.severity.as_str(),
                violation.message.as_str(),
            )
        })
        .collect();
    assert_eq!(
        lifted,
        [
            ("license", "error", "License expired"),
            ("training", "warning", "Training due soon"),
        ],
    );
}

#[test]
fn rejects_even_an_unused_declared_import() {
    let source = FIXTURE.replace(
        ";; additional imports",
        r#"(import "unused-host-function" (func))"#,
    );
    let (binary, digest) = fixture_binary(&source);
    let error = PluginHost::new()
        .unwrap()
        .load(&binary, digest)
        .err()
        .expect("declared import must be rejected");
    assert!(matches!(error, PluginError::ImportsForbidden), "{error:?}");
}

#[test]
fn finite_scoring_loop_runs_out_of_fuel() {
    let source = FIXTURE.replace(
        ";; extra score work",
        "(local $remaining i32)
        (local.set $remaining (i32.const 1000000))
        (loop $consume
          (local.set $remaining (i32.sub (local.get $remaining) (i32.const 1)))
          (br_if $consume (local.get $remaining)))",
    );
    let (binary, digest) = fixture_binary(&source);
    let plugin = PluginHost::new().unwrap().load(&binary, digest).unwrap();
    let (candidate, job) = contexts();

    let error = plugin
        .score(&candidate, &job)
        .expect_err("finite loop must exceed the fuel budget");
    assert!(
        matches!(&error, PluginError::Execution(source)
            if source.downcast_ref::<Trap>() == Some(&Trap::OutOfFuel)),
        "{error:?}"
    );
}

#[test]
fn rejects_an_oversized_score_explanation() {
    let source = FIXTURE
        .replace("fixture score above the cap", &"x".repeat(513))
        .replace(
            "(i32.const 512) (i32.const 27)",
            "(i32.const 512) (i32.const 513)",
        );
    let (binary, digest) = fixture_binary(&source);
    let plugin = PluginHost::new().unwrap().load(&binary, digest).unwrap();
    let (candidate, job) = contexts();

    let error = plugin
        .score(&candidate, &job)
        .expect_err("513-byte explanation must be rejected");
    assert!(matches!(error, PluginError::OutputLimit), "{error:?}");
}

#[test]
fn guest_scoring_errors_do_not_echo_guest_text() {
    let source = FIXTURE
        .replace(
            "(i32.store8 (i32.const 0) (i32.const 0))",
            "(i32.store8 (i32.const 0) (i32.const 1))",
        )
        .replace(
            "(f64.store (i32.const 8) (f64.const 0.35))",
            "(call $write-string (i32.const 8) (i32.const 512) (i32.const 27))",
        );
    let (binary, digest) = fixture_binary(&source);
    let plugin = PluginHost::new().unwrap().load(&binary, digest).unwrap();
    let (candidate, job) = contexts();

    let error = plugin
        .score(&candidate, &job)
        .expect_err("guest returned err");
    assert!(matches!(error, PluginError::GuestRejected), "{error:?}");
    assert!(!error.to_string().contains("fixture score above the cap"));
}

#[test]
fn requires_the_pinned_artifact_and_both_hooks() {
    let host = PluginHost::new().unwrap();
    let (binary, mut digest) = fixture_binary(FIXTURE);
    digest[0] ^= 1;
    assert!(matches!(
        host.load(&binary, digest),
        Err(PluginError::DigestMismatch)
    ));
    assert!(matches!(
        host.load(&[], [0; 32]),
        Err(PluginError::ArtifactSize)
    ));

    let (binary, digest) = fixture_binary("(component)");
    assert!(matches!(
        host.load(&binary, digest),
        Err(PluginError::InvalidComponent(_))
    ));
}

#[test]
fn enforces_the_linear_memory_limit() {
    let host = PluginHost::new().unwrap();
    let (candidate, job) = contexts();
    for (pages, succeeds) in [(256, true), (257, false)] {
        let source = FIXTURE.replace(
            r#"(memory (export "memory") 1)"#,
            &format!(r#"(memory (export "memory") {pages})"#),
        );
        let (binary, digest) = fixture_binary(&source);
        let plugin = host.load(&binary, digest).unwrap();
        let result = plugin.score(&candidate, &job);
        if succeeds {
            assert_eq!(result.unwrap().delta, 0.15);
        } else {
            assert!(matches!(result, Err(PluginError::Execution(_))));
        }
    }
}

#[test]
fn rejects_invalid_input_and_non_finite_adjustments() {
    let source = FIXTURE.replace("(f64.const 0.35)", "(f64.const nan)");
    let (binary, digest) = fixture_binary(&source);
    let plugin = PluginHost::new().unwrap().load(&binary, digest).unwrap();
    let (mut candidate, job) = contexts();
    assert!(matches!(
        plugin.score(&candidate, &job),
        Err(PluginError::InvalidAdjustment)
    ));

    candidate.skill_score = f64::INFINITY;
    assert!(matches!(
        plugin.score(&candidate, &job),
        Err(PluginError::InvalidInputScore)
    ));

    candidate.skill_score = 0.75;
    candidate.certifications = vec!["fixture".into(); 33];
    assert!(matches!(
        plugin.validate_assignment(&candidate, &job),
        Err(PluginError::InputLimit)
    ));
}

#[test]
fn caps_the_number_of_compliance_violations() {
    let host = PluginHost::new().unwrap();
    let (candidate, job) = contexts();
    for (count, succeeds) in [(32, true), (33, false)] {
        // Use a zeroed range before the fixture heap to encode in-bounds empty strings.
        let source = FIXTURE
            .replace(
                "(i32.const 32) (i32.const 64)",
                "(i32.const 32) (i32.const 1024)",
            )
            .replace(
                "(i32.const 36) (i32.const 2)",
                &format!("(i32.const 36) (i32.const {count})"),
            );
        let (binary, digest) = fixture_binary(&source);
        let plugin = host.load(&binary, digest).unwrap();
        let result = plugin.validate_assignment(&candidate, &job);
        if succeeds {
            assert_eq!(result.unwrap().len(), count);
        } else {
            assert!(matches!(result, Err(PluginError::OutputLimit)));
        }
    }
}
