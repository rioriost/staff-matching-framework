//! Standalone host for explicitly digest-pinned, self-contained tenant components.
//! Compilation belongs off the request path; this crate does not publish or enroll plugins.

#![cfg_attr(all(test, coverage_nightly), feature(coverage_attribute))]

use sha2::{Digest, Sha256};
use std::{
    fmt, io,
    sync::{Arc, Condvar, Mutex},
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};
use wasmtime::component::{Component, Linker};
use wasmtime::{Config, Engine, Store, StoreLimits, StoreLimitsBuilder, Trap, UpdateDeadline};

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
const HOOK_TIME_BUDGET: Duration = Duration::from_millis(5);
const EPOCH_TICK: Duration = Duration::from_millis(1);
const MAX_INPUT_TEXT_BYTES: usize = 128;
const MAX_CERTIFICATIONS: usize = 32;
const MAX_OUTPUT_TEXT_BYTES: usize = 512;
const MAX_VIOLATIONS: usize = 32;
const MAX_DELTA: f64 = 0.15;

#[derive(Debug)]
pub enum PluginError {
    Engine(wasmtime::Error),
    EpochClock(io::Error),
    ArtifactSize,
    DigestMismatch,
    InvalidComponent(wasmtime::Error),
    ImportsForbidden,
    Execution(wasmtime::Error),
    DeadlineExceeded,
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
            Self::EpochClock(error) => write!(f, "Component epoch clock failed to start: {error}"),
            Self::ArtifactSize => write!(f, "Component size must be in 1..={MAX_COMPONENT_BYTES}"),
            Self::DigestMismatch => f.write_str("Component SHA-256 digest mismatch"),
            Self::InvalidComponent(error) => write!(f, "Invalid tenant component: {error}"),
            Self::ImportsForbidden => f.write_str("Tenant components must have no host imports"),
            Self::Execution(error) => write!(f, "Tenant component execution failed: {error}"),
            Self::DeadlineExceeded => f.write_str("Tenant component exceeded its call time budget"),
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
    clock: Arc<EpochClock>,
}

impl PluginHost {
    pub fn new() -> Result<Self, PluginError> {
        let mut config = Config::new();
        config
            .consume_fuel(true)
            .epoch_interruption(true)
            .max_wasm_stack(MAX_WASM_STACK_BYTES)
            .wasm_memory64(false)
            .wasm_multi_memory(false);
        let engine = Engine::new(&config).map_err(PluginError::Engine)?;
        let clock = Arc::new(EpochClock::new(engine.clone()).map_err(PluginError::EpochClock)?);
        Ok(Self { engine, clock })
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
        Ok(CompiledPlugin {
            pre,
            clock: Arc::clone(&self.clock),
        })
    }
}

#[derive(Default)]
struct EpochState {
    active: usize,
    stopped: bool,
}

struct EpochClock {
    state: Arc<(Mutex<EpochState>, Condvar)>,
    worker: Option<JoinHandle<()>>,
}

impl EpochClock {
    fn new(engine: Engine) -> io::Result<Self> {
        let state = Arc::new((Mutex::new(EpochState::default()), Condvar::new()));
        let worker_state = Arc::clone(&state);
        let worker = thread::Builder::new()
            .name("staffmatch-wasm-epoch".into())
            .spawn(move || {
                let (lock, wake) = &*worker_state;
                let mut state = lock.lock().expect("epoch state lock poisoned");
                loop {
                    state = wake
                        .wait_while(state, |state| state.active == 0 && !state.stopped)
                        .expect("epoch state lock poisoned");
                    if state.stopped {
                        break;
                    }
                    let (next_state, _) = wake
                        .wait_timeout_while(state, EPOCH_TICK, |state| !state.stopped)
                        .expect("epoch state lock poisoned");
                    state = next_state;
                    if state.active != 0 && !state.stopped {
                        engine.increment_epoch();
                    }
                }
            })?;
        Ok(Self {
            state,
            worker: Some(worker),
        })
    }

    fn enter(&self) -> EpochActivity<'_> {
        let (lock, wake) = &*self.state;
        let mut state = lock.lock().expect("epoch state lock poisoned");
        state.active += 1;
        if state.active == 1 {
            wake.notify_one();
        }
        EpochActivity(lock)
    }
}

impl Drop for EpochClock {
    fn drop(&mut self) {
        let (lock, wake) = &*self.state;
        lock.lock().expect("epoch state lock poisoned").stopped = true;
        wake.notify_one();
        if let Some(worker) = self.worker.take() {
            worker.join().expect("epoch clock worker panicked");
        }
    }
}

struct EpochActivity<'a>(&'a Mutex<EpochState>);

impl Drop for EpochActivity<'_> {
    fn drop(&mut self) {
        self.0.lock().expect("epoch state lock poisoned").active -= 1;
    }
}

fn deadline_reached(now: Instant, deadline: Instant) -> bool {
    now >= deadline
}

fn set_call_deadline<T>(store: &mut Store<T>, deadline: Instant) {
    store.set_epoch_deadline(1);
    store.epoch_deadline_callback(move |_| {
        // Epochs are shared by the engine, but this wall-clock deadline belongs to one store.
        Ok(if deadline_reached(Instant::now(), deadline) {
            UpdateDeadline::Interrupt
        } else {
            UpdateDeadline::Continue(1)
        })
    });
}

fn execution_error(error: wasmtime::Error) -> PluginError {
    if error.downcast_ref::<Trap>() == Some(&Trap::Interrupt) {
        PluginError::DeadlineExceeded
    } else {
        PluginError::Execution(error)
    }
}

fn reject_late_success<T>(
    result: Result<T, PluginError>,
    deadline: Instant,
) -> Result<T, PluginError> {
    if result.is_ok() && deadline_reached(Instant::now(), deadline) {
        return Err(PluginError::DeadlineExceeded);
    }
    result
}

pub struct CompiledPlugin {
    pre: wit::TenantExtensionPre<StoreLimits>,
    clock: Arc<EpochClock>,
}

impl CompiledPlugin {
    fn instantiate(
        &self,
        candidate: &CandidateContext,
        job: &JobOrderContext,
        deadline: Instant,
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

        let mut store = self.fresh_store(deadline)?;
        let binding = self.pre.instantiate(&mut store).map_err(execution_error)?;
        Ok((store, binding))
    }

    fn fresh_store(&self, deadline: Instant) -> Result<Store<StoreLimits>, PluginError> {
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
        set_call_deadline(&mut store, deadline);
        store
            .set_fuel(FUEL_PER_CALL)
            .map_err(PluginError::Execution)?;
        Ok(store)
    }

    fn invoke<T>(
        &self,
        candidate: &CandidateContext,
        job: &JobOrderContext,
        deadline: Instant,
        call: impl FnOnce(&mut Store<StoreLimits>, wit::TenantExtension) -> Result<T, PluginError>,
    ) -> Result<T, PluginError> {
        let activity = self.clock.enter();
        let result = self
            .instantiate(candidate, job, deadline)
            .and_then(|(mut store, binding)| call(&mut store, binding));
        drop(activity);
        reject_late_success(result, deadline)
    }

    pub fn score(
        &self,
        candidate: &CandidateContext,
        job: &JobOrderContext,
    ) -> Result<ScoreAdjustment, PluginError> {
        self.score_before(candidate, job, Instant::now() + HOOK_TIME_BUDGET)
    }

    fn score_before(
        &self,
        candidate: &CandidateContext,
        job: &JobOrderContext,
        deadline: Instant,
    ) -> Result<ScoreAdjustment, PluginError> {
        self.invoke(candidate, job, deadline, |store, binding| {
            let adjustment = binding
                .staffmatch_extensibility_scoring_hook()
                .call_compute_adjustment(store, candidate, job)
                .map_err(execution_error)?;
            check_score_output(adjustment)
        })
    }

    pub fn validate_assignment(
        &self,
        candidate: &CandidateContext,
        job: &JobOrderContext,
    ) -> Result<Vec<ValidationViolation>, PluginError> {
        self.validate_assignment_before(candidate, job, Instant::now() + HOOK_TIME_BUDGET)
    }

    fn validate_assignment_before(
        &self,
        candidate: &CandidateContext,
        job: &JobOrderContext,
        deadline: Instant,
    ) -> Result<Vec<ValidationViolation>, PluginError> {
        self.invoke(candidate, job, deadline, |store, binding| {
            // Canonical ABI lifting meters the list and string allocations against the store's fuel.
            let violations = binding
                .staffmatch_extensibility_compliance_hook()
                .call_validate_assignment(store, candidate, job)
                .map_err(execution_error)?;
            check_compliance_output(violations)
        })
    }
}

fn check_score_output(
    result: Result<ScoreAdjustment, String>,
) -> Result<ScoreAdjustment, PluginError> {
    let mut adjustment = result.map_err(|_| PluginError::GuestRejected)?;
    if !adjustment.delta.is_finite() {
        return Err(PluginError::InvalidAdjustment);
    }
    check_output_text(&[&adjustment.reason_code, &adjustment.explanation])?;
    adjustment.delta = adjustment.delta.clamp(-MAX_DELTA, MAX_DELTA);
    Ok(adjustment)
}

fn check_compliance_output(
    violations: Vec<ValidationViolation>,
) -> Result<Vec<ValidationViolation>, PluginError> {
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

fn check_output_text(values: &[&str]) -> Result<(), PluginError> {
    if values
        .iter()
        .any(|value| value.len() > MAX_OUTPUT_TEXT_BYTES)
    {
        return Err(PluginError::OutputLimit);
    }
    Ok(())
}

#[cfg(test)]
#[cfg_attr(coverage_nightly, coverage(off))]
mod component_tests;

#[cfg(test)]
#[cfg_attr(coverage_nightly, coverage(off))]
mod admission_oracle_tests;

#[cfg(test)]
#[cfg_attr(coverage_nightly, coverage(off))]
#[path = "../tests/support/mod.rs"]
mod test_support;

#[cfg(test)]
#[cfg_attr(coverage_nightly, coverage(off))]
mod tests {
    use super::*;
    use wasmtime::{Instance, Module};

    #[test]
    fn timer_interrupts_expired_guest_without_interrupting_another_store() {
        let host = PluginHost::new().unwrap();
        let binary =
            wat::parse_str(r#"(module (func (export "run") (result i32) i32.const 42))"#).unwrap();
        let module = Module::from_binary(&host.engine, &binary).unwrap();
        let mut expired = Store::new(&host.engine, ());
        expired.set_fuel(FUEL_PER_CALL).unwrap();
        set_call_deadline(&mut expired, Instant::now());
        let expired_run = Instance::new(&mut expired, &module, &[])
            .unwrap()
            .get_typed_func::<(), i32>(&mut expired, "run")
            .unwrap();

        let mut live = Store::new(&host.engine, ());
        live.set_fuel(FUEL_PER_CALL).unwrap();
        let stop = Instant::now() + Duration::from_secs(5);
        set_call_deadline(&mut live, stop);
        let live_run = Instance::new(&mut live, &module, &[])
            .unwrap()
            .get_typed_func::<(), i32>(&mut live, "run")
            .unwrap();

        let _active = host.clock.enter();
        let _other_active = host.clock.enter();
        loop {
            match expired_run.call(&mut expired, ()) {
                Err(error) => {
                    assert!(matches!(
                        execution_error(error),
                        PluginError::DeadlineExceeded
                    ));
                    break;
                }
                Ok(_) => {
                    assert!(Instant::now() < stop, "clock failed to advance the epoch");
                    thread::sleep(EPOCH_TICK);
                }
            }
        }
        assert_eq!(live_run.call(&mut live, ()).unwrap(), 42);
    }

    #[test]
    fn an_expired_success_is_discarded_but_existing_failures_are_preserved() {
        let expired = Instant::now();
        assert!(matches!(
            reject_late_success(Ok(0.15), expired),
            Err(PluginError::DeadlineExceeded)
        ));
        assert!(matches!(
            reject_late_success::<()>(Err(PluginError::GuestRejected), expired),
            Err(PluginError::GuestRejected)
        ));
    }
}
