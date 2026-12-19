use sha2::{Digest, Sha256};
use staff_matching_wasm_plugin_host::{CandidateContext, JobOrderContext};

pub const FIXTURE: &str = include_str!("../fixtures/tenant-extension.wat");

pub fn fixture_binary(source: &str) -> (Vec<u8>, [u8; 32]) {
    let binary = wat::parse_str(source).expect("valid fixture WAT");
    let digest = Sha256::digest(&binary).into();
    (binary, digest)
}

pub fn contexts() -> (CandidateContext, JobOrderContext) {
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
