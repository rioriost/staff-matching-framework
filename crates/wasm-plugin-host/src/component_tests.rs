use super::{CandidateContext, JobOrderContext, PluginError, PluginHost};
use sha2::{Digest, Sha256};
use std::time::{Duration, Instant};
use wasmtime::Trap;

#[path = "../tests/support/mod.rs"]
mod support;
use support::{contexts, fixture_binary, FIXTURE};

fn functional_deadline() -> Instant {
    Instant::now() + Duration::from_secs(5)
}

#[test]
fn calls_real_component_hooks_and_lifts_results() {
    let (binary, digest) = fixture_binary(FIXTURE);
    let plugin = PluginHost::new().unwrap().load(&binary, digest).unwrap();
    let (candidate, job) = contexts();

    let score = plugin
        .score_before(&candidate, &job, functional_deadline())
        .unwrap();
    assert_eq!(score.delta, 0.15);
    assert_eq!(score.reason_code, "bonus");
    assert_eq!(score.explanation, "fixture score above the cap");
    assert_eq!(
        plugin
            .score_before(&candidate, &job, functional_deadline())
            .unwrap()
            .delta,
        score.delta,
        "a scoring call must not reuse the previous instance"
    );

    let violations = plugin
        .validate_assignment_before(&candidate, &job, functional_deadline())
        .unwrap();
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
fn both_component_hooks_reject_expired_calls() {
    let (binary, digest) = fixture_binary(FIXTURE);
    let plugin = PluginHost::new().unwrap().load(&binary, digest).unwrap();
    let (candidate, job) = contexts();
    let expired = Instant::now();

    assert!(matches!(
        plugin.score_before(&candidate, &job, expired),
        Err(PluginError::DeadlineExceeded)
    ));
    assert!(matches!(
        plugin.validate_assignment_before(&candidate, &job, expired),
        Err(PluginError::DeadlineExceeded)
    ));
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
fn non_terminating_component_hooks_run_out_of_fuel() {
    let (binary, digest) = fixture_binary(FIXTURE);
    let plugin = PluginHost::new().unwrap().load(&binary, digest).unwrap();
    let (mut candidate, job) = contexts();
    candidate.commute_minutes = u32::MAX;

    for error in [
        plugin
            .score_before(&candidate, &job, functional_deadline())
            .expect_err("non-terminating scoring hook must be stopped"),
        plugin
            .validate_assignment_before(&candidate, &job, functional_deadline())
            .expect_err("non-terminating compliance hook must be stopped"),
    ] {
        assert!(
            matches!(&error, PluginError::Execution(source)
                if source.downcast_ref::<Trap>() == Some(&Trap::OutOfFuel)),
            "{error:?}"
        );
    }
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
        .score_before(&candidate, &job, functional_deadline())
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
        .score_before(&candidate, &job, functional_deadline())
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

    let text = FIXTURE.as_bytes();
    assert!(matches!(
        host.load(text, Sha256::digest(text).into()),
        Err(PluginError::InvalidComponent(_))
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
        let result = plugin.score_before(&candidate, &job, functional_deadline());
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
        plugin.score_before(&candidate, &job, functional_deadline()),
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
        let result = plugin.validate_assignment_before(&candidate, &job, functional_deadline());
        if succeeds {
            assert_eq!(result.unwrap().len(), count);
        } else {
            assert!(matches!(result, Err(PluginError::OutputLimit)));
        }
    }
}
