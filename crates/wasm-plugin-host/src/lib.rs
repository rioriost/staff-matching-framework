//! Standalone host for explicitly digest-pinned, self-contained tenant components.
//! Compilation belongs off the request path; this crate does not publish or enroll plugins.

use sha2::{Digest, Sha256};
use std::fmt;
use wasmtime::component::{Component, Linker};
use wasmtime::{Config, Engine, Store, StoreLimits, StoreLimitsBuilder};

mod wit {
    wasmtime::component::bindgen!({
        path: "../../contracts/plugin-abi.wit",
        world: "tenant-extension",
    });
}

pub use wit::staffmatch::extensibility::types::{
    CandidateContext, JobOrderContext, ScoreAdjustment, ValidationViolation,
};

const MAX_COMPONENT_BYTES: usize = 1024 * 1024;
const MAX_LINEAR_MEMORY_BYTES: usize = 16 * 1024 * 1024;
const MAX_WASM_STACK_BYTES: usize = 256 * 1024;
const FUEL_PER_CALL: u64 = 500_000;
const MAX_INPUT_TEXT_BYTES: usize = 128;
const MAX_CERTIFICATIONS: usize = 32;
const MAX_OUTPUT_TEXT_BYTES: usize = 512;
const MAX_VIOLATIONS: usize = 32;
const MAX_DELTA: f64 = 0.15;

#[derive(Debug)]
pub enum PluginError {
    Engine(wasmtime::Error),
    ArtifactSize,
    DigestMismatch,
    InvalidComponent(wasmtime::Error),
    ImportsForbidden,
    Execution(wasmtime::Error),
    InputLimit,
    InvalidInputScore,
    InvalidAdjustment,
    OutputLimit,
    GuestRejected,
}

impl fmt::Display for PluginError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Engine(error) => write!(f, "Component engine initialization failed: {error}"),
            Self::ArtifactSize => write!(f, "Component size must be in 1..={MAX_COMPONENT_BYTES}"),
            Self::DigestMismatch => f.write_str("Component SHA-256 digest mismatch"),
            Self::InvalidComponent(error) => write!(f, "Invalid tenant component: {error}"),
            Self::ImportsForbidden => f.write_str("Tenant components must have no host imports"),
            Self::Execution(error) => write!(f, "Tenant component execution failed: {error}"),
            Self::InputLimit => f.write_str("Tenant component input exceeds its size limit"),
            Self::InvalidInputScore => f.write_str("Input scores must be finite and in [0, 1]"),
            Self::InvalidAdjustment => f.write_str("Component adjustment must be finite"),
            Self::OutputLimit => f.write_str("Tenant component output exceeds its size limit"),
            Self::GuestRejected => f.write_str("Tenant component rejected scoring"),
        }
    }
}

impl std::error::Error for PluginError {}

pub struct PluginHost {
    engine: Engine,
}

impl PluginHost {
    pub fn new() -> Result<Self, PluginError> {
        let mut config = Config::new();
        config
            .consume_fuel(true)
            .max_wasm_stack(MAX_WASM_STACK_BYTES)
            .wasm_memory64(false)
            .wasm_multi_memory(false);
        let engine = Engine::new(&config).map_err(PluginError::Engine)?;
        Ok(Self { engine })
    }

    /// `expected_sha256` must come from trusted publication metadata, not the artifact source.
    pub fn load(
        &self,
        bytes: &[u8],
        expected_sha256: [u8; 32],
    ) -> Result<CompiledPlugin, PluginError> {
        if bytes.is_empty() || bytes.len() > MAX_COMPONENT_BYTES {
            return Err(PluginError::ArtifactSize);
        }
        if <[u8; 32]>::from(Sha256::digest(bytes)) != expected_sha256 {
            return Err(PluginError::DigestMismatch);
        }

        let component =
            Component::from_binary(&self.engine, bytes).map_err(PluginError::InvalidComponent)?;
        if component
            .component_type()
            .imports(&self.engine)
            .next()
            .is_some()
        {
            return Err(PluginError::ImportsForbidden);
        }

        let pre = Linker::new(&self.engine)
            .instantiate_pre(&component)
            .and_then(wit::TenantExtensionPre::new)
            .map_err(PluginError::InvalidComponent)?;
        Ok(CompiledPlugin { pre })
    }
}

pub struct CompiledPlugin {
    pre: wit::TenantExtensionPre<StoreLimits>,
}

impl CompiledPlugin {
    fn instantiate(
        &self,
        candidate: &CandidateContext,
        job: &JobOrderContext,
    ) -> Result<(Store<StoreLimits>, wit::TenantExtension), PluginError> {
        if ![candidate.skill_score, candidate.shift_preference_match]
            .iter()
            .all(|score| (0.0..=1.0).contains(score))
        {
            return Err(PluginError::InvalidInputScore);
        }
        if [&candidate.staff_id, &job.job_id, &job.category_code]
            .iter()
            .any(|value| value.len() > MAX_INPUT_TEXT_BYTES)
            || [&candidate.certifications, &job.required_certifications]
                .iter()
                .any(|values| {
                    values.len() > MAX_CERTIFICATIONS
                        || values
                            .iter()
                            .any(|value| value.len() > MAX_INPUT_TEXT_BYTES)
                })
        {
            return Err(PluginError::InputLimit);
        }

        // Wasmtime's size limit is per linear memory.
        let limits = StoreLimitsBuilder::new()
            .memories(1)
            .memory_size(MAX_LINEAR_MEMORY_BYTES)
            .instances(16)
            .tables(4)
            .table_elements(1024)
            .trap_on_grow_failure(true)
            .build();
        let mut store = Store::new(self.pre.engine(), limits);
        store.limiter(|limits| limits);
        store
            .set_fuel(FUEL_PER_CALL)
            .map_err(PluginError::Execution)?;
        let binding = self
            .pre
            .instantiate(&mut store)
            .map_err(PluginError::Execution)?;
        Ok((store, binding))
    }

    pub fn score(
        &self,
        candidate: &CandidateContext,
        job: &JobOrderContext,
    ) -> Result<ScoreAdjustment, PluginError> {
        let (mut store, binding) = self.instantiate(candidate, job)?;
        let mut adjustment = binding
            .staffmatch_extensibility_scoring_hook()
            .call_compute_adjustment(&mut store, candidate, job)
            .map_err(PluginError::Execution)?
            .map_err(|_| PluginError::GuestRejected)?;
        if !adjustment.delta.is_finite() {
            return Err(PluginError::InvalidAdjustment);
        }
        check_output_text(&[&adjustment.reason_code, &adjustment.explanation])?;
        adjustment.delta = adjustment.delta.clamp(-MAX_DELTA, MAX_DELTA);
        Ok(adjustment)
    }

    pub fn validate_assignment(
        &self,
        candidate: &CandidateContext,
        job: &JobOrderContext,
    ) -> Result<Vec<ValidationViolation>, PluginError> {
        let (mut store, binding) = self.instantiate(candidate, job)?;
        // Canonical ABI lifting meters the list and string allocations against the store's fuel.
        let violations = binding
            .staffmatch_extensibility_compliance_hook()
            .call_validate_assignment(&mut store, candidate, job)
            .map_err(PluginError::Execution)?;
        if violations.len() > MAX_VIOLATIONS {
            return Err(PluginError::OutputLimit);
        }
        for violation in &violations {
            check_output_text(&[
                &violation.rule_code,
                &violation.severity,
                &violation.message,
            ])?;
        }
        Ok(violations)
    }
}

fn check_output_text(values: &[&str]) -> Result<(), PluginError> {
    if values
        .iter()
        .any(|value| value.len() > MAX_OUTPUT_TEXT_BYTES)
    {
        return Err(PluginError::OutputLimit);
    }
    Ok(())
}
