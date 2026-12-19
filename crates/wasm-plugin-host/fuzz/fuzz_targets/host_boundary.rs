#![no_main]

use libfuzzer_sys::{arbitrary::Unstructured, fuzz_target};
use sha2::{Digest, Sha256};
use staff_matching_wasm_plugin_host::{
    CandidateContext, CompiledPlugin, JobOrderContext, PluginError, PluginHost,
};
use std::sync::LazyLock;
use wasmtime::Trap;

const MAX_FUZZ_BYTES: usize = 512;
const MAX_TEXT_BYTES: usize = 128;
const MAX_CERTIFICATIONS: usize = 32;
const MAX_DELTA: f64 = 0.15;

struct Fixture {
    host: PluginHost,
    binary: Vec<u8>,
    digest: [u8; 32],
    plugin: CompiledPlugin,
}

static FIXTURE: LazyLock<Fixture> = LazyLock::new(|| {
    let host = PluginHost::new().expect("initialize Wasmtime host");
    let binary = wat::parse_str(include_str!("../../tests/fixtures/tenant-extension.wat"))
        .expect("parse the synthetic fixture");
    let digest = sha256(&binary);
    let plugin = host.load(&binary, digest).expect("compile the fixture");
    Fixture {
        host,
        binary,
        digest,
        plugin,
    }
});

fn sha256(bytes: &[u8]) -> [u8; 32] {
    Sha256::digest(bytes).into()
}

fn check_loader(fixture: &Fixture, data: &mut Unstructured<'_>) {
    let Fixture {
        host,
        binary,
        digest,
        ..
    } = fixture;

    assert!(matches!(
        host.load(&[], sha256(&[])),
        Err(PluginError::ArtifactSize)
    ));

    let mut wrong_digest = *digest;
    let digest_byte = data.int_in_range(0..=31usize).unwrap_or_default();
    wrong_digest[digest_byte] ^= 1;
    assert!(matches!(
        host.load(binary, wrong_digest),
        Err(PluginError::DigestMismatch)
    ));

    // Stay inside the fixed header; fuzz bytes are selectors, not guest code.
    let end = data.int_in_range(1..=7usize).unwrap_or(1);
    let truncated = &binary[..end];
    assert!(matches!(
        host.load(truncated, sha256(truncated)),
        Err(PluginError::InvalidComponent(_))
    ));

    let mut bad_magic = binary.clone();
    let magic_byte = data.int_in_range(0..=3usize).unwrap_or_default();
    bad_magic[magic_byte] ^= 1;
    assert!(matches!(
        host.load(&bad_magic, sha256(&bad_magic)),
        Err(PluginError::InvalidComponent(_))
    ));
}

fn input_score(data: &mut Unstructured<'_>) -> f64 {
    match data.int_in_range(0..=7u8).unwrap_or_default() {
        5 => f64::NAN,
        6 => f64::INFINITY,
        7 => f64::from_bits(data.arbitrary().unwrap_or_default()),
        _ => f64::from(data.arbitrary::<u16>().unwrap_or_default()) / f64::from(u16::MAX),
    }
}

fn text(template: &str, len: usize) -> String {
    let end = template.floor_char_boundary(len.min(template.len()));
    let mut value = template[..end].to_owned();
    value.extend(std::iter::repeat_n('x', len - end));
    value
}

fn input_len(data: &mut Unstructured<'_>, limit: usize) -> usize {
    data.int_in_range(0..=limit + 1).unwrap_or_default()
}

fn is_metered_failure(error: &PluginError, loop_requested: bool) -> bool {
    // Sanitizer and scheduler delays are measured separately by the timing harness.
    matches!(error, PluginError::DeadlineExceeded)
        || (loop_requested
            && matches!(error, PluginError::Execution(source)
                if source.downcast_ref::<Trap>() == Some(&Trap::OutOfFuel)))
}

fn check_hooks(plugin: &CompiledPlugin, mut data: Unstructured<'_>) {
    let loop_requested = data.int_in_range(0..=7u8).unwrap_or_default() == 7;
    let skill_score = input_score(&mut data);
    let shift_preference_match = input_score(&mut data);
    let (commute, wage_expectation, offered_wage, hazard_level, night_shift_required) = data
        .arbitrary::<(u32, u32, u32, u8, bool)>()
        .unwrap_or_default();
    let [staff_len, job_len, category_len, candidate_cert_len, required_cert_len] =
        [(); 5].map(|()| input_len(&mut data, MAX_TEXT_BYTES));
    let counts = [(); 2].map(|()| input_len(&mut data, MAX_CERTIFICATIONS));
    let [candidate_count, required_count] = counts;
    let template = String::from_utf8_lossy(data.take_rest());

    let candidate = CandidateContext {
        staff_id: text(&template, staff_len),
        skill_score,
        commute_minutes: if loop_requested {
            u32::MAX
        } else {
            commute.min(u32::MAX - 1)
        },
        hourly_wage_expectation: wage_expectation,
        certifications: vec![text(&template, candidate_cert_len); candidate_count],
        shift_preference_match,
    };
    let job = JobOrderContext {
        job_id: text(&template, job_len),
        category_code: text(&template, category_len),
        offered_hourly_wage: offered_wage,
        required_certifications: vec![text(&template, required_cert_len); required_count],
        hazard_level,
        night_shift_required,
    };

    let scores_valid = [skill_score, shift_preference_match]
        .into_iter()
        .all(|score| (0.0..=1.0).contains(&score));
    let input_oversized = staff_len > MAX_TEXT_BYTES
        || job_len > MAX_TEXT_BYTES
        || category_len > MAX_TEXT_BYTES
        || (candidate_count > 0 && candidate_cert_len > MAX_TEXT_BYTES)
        || (required_count > 0 && required_cert_len > MAX_TEXT_BYTES)
        || counts.into_iter().any(|count| count > MAX_CERTIFICATIONS);
    let score = plugin.score(&candidate, &job);
    let compliance = plugin.validate_assignment(&candidate, &job);
    if !scores_valid {
        assert!(matches!(score, Err(PluginError::InvalidInputScore)));
        assert!(matches!(compliance, Err(PluginError::InvalidInputScore)));
        return;
    }
    if input_oversized {
        assert!(matches!(score, Err(PluginError::InputLimit)));
        assert!(matches!(compliance, Err(PluginError::InputLimit)));
        return;
    }

    match score {
        Ok(score) if !loop_requested => {
            assert!(score.delta.is_finite() && (-MAX_DELTA..=MAX_DELTA).contains(&score.delta));
        }
        Err(error) if is_metered_failure(&error, loop_requested) => {}
        outcome => panic!("unexpected score result (loop_requested={loop_requested}): {outcome:?}"),
    }
    match compliance {
        Ok(violations) if !loop_requested => assert_eq!(violations.len(), 2),
        Err(error) if is_metered_failure(&error, loop_requested) => {}
        outcome => {
            panic!("unexpected compliance result (loop_requested={loop_requested}): {outcome:?}")
        }
    }
}

fuzz_target!(|bytes: &[u8]| {
    let mut data = Unstructured::new(&bytes[..bytes.len().min(MAX_FUZZ_BYTES)]);
    check_loader(&FIXTURE, &mut data);
    check_hooks(&FIXTURE.plugin, data);
});
