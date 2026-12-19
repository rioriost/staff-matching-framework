use serde_json::json;
use staff_matching_wasm_plugin_host::{CandidateContext, JobOrderContext, PluginError, PluginHost};
use std::{hint::black_box, time::Instant};
use wasmtime::Trap;

#[path = "../tests/support/mod.rs"]
mod fixture;

const LIMIT_NS: u128 = 5_000_000;
const WARMUP: usize = 3;

fn measure<T>(
    samples: usize,
    mut run: impl FnMut() -> Result<T, PluginError>,
    verify: impl Fn(Result<T, PluginError>),
) -> (Vec<u128>, usize) {
    let mut deadline_exceeded = 0;
    let mut inspect = |result| {
        if matches!(result, Err(PluginError::DeadlineExceeded)) {
            deadline_exceeded += 1;
        } else {
            verify(result);
        }
    };
    for _ in 0..WARMUP {
        inspect(run());
    }
    let samples_ns = (0..samples)
        .map(|_| {
            let start = Instant::now();
            let result = black_box(run());
            let nanos = start.elapsed().as_nanos();
            inspect(result);
            nanos
        })
        .collect();
    (samples_ns, deadline_exceeded)
}

fn assert_out_of_fuel<T>(result: Result<T, PluginError>) {
    assert!(matches!(result, Err(PluginError::Execution(error))
        if error.downcast_ref::<Trap>() == Some(&Trap::OutOfFuel)));
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    if cfg!(debug_assertions) {
        return Err("Run hook_timing with --release".into());
    }
    let samples_per_hook = std::env::args()
        .nth(1)
        .map(|arg| arg.parse::<usize>())
        .transpose()?
        .unwrap_or(10_000);
    if !(1..=1_000_000).contains(&samples_per_hook) {
        return Err("Choose between 1 and 1,000,000 samples per workload".into());
    }

    let (binary, digest) = fixture::fixture_binary(fixture::FIXTURE);
    let plugin = PluginHost::new()?.load(&binary, digest)?;
    let (candidate, job) = fixture::contexts();
    let (mut overloaded_candidate, _) = fixture::contexts();
    overloaded_candidate.commute_minutes = u32::MAX;

    let workloads = [
        (
            "score",
            measure(
                samples_per_hook,
                || plugin.score(&candidate, &job),
                |result| assert_eq!(result.expect("fixture score").delta, 0.15),
            ),
        ),
        (
            "compliance",
            measure(
                samples_per_hook,
                || plugin.validate_assignment(&candidate, &job),
                |result| assert_eq!(result.expect("fixture violations").len(), 2),
            ),
        ),
        (
            "fuel_trap",
            measure(
                samples_per_hook,
                || plugin.score(&overloaded_candidate, &job),
                assert_out_of_fuel,
            ),
        ),
        (
            "compliance_fuel_trap",
            measure(
                samples_per_hook,
                || plugin.validate_assignment(&overloaded_candidate, &job),
                assert_out_of_fuel,
            ),
        ),
    ];
    let mut exceeded = false;
    let reports: serde_json::Map<_, _> = workloads
        .into_iter()
        .map(|(name, (samples_ns, deadline_exceeded))| {
            let over_5ms = samples_ns.iter().filter(|&&ns| ns > LIMIT_NS).count();
            exceeded |= over_5ms > 0 || deadline_exceeded > 0;
            (
                name.to_owned(),
                json!({
                    "max_ns": samples_ns.iter().max(),
                    "over_5ms": over_5ms,
                    "deadline_exceeded_including_warmup": deadline_exceeded,
                    "samples_ns": samples_ns,
                }),
            )
        })
        .collect();
    println!(
        "{}",
        json!({
            "commit": std::env::var("BENCHMARK_COMMIT").ok(),
            "rustc": std::env::var("BENCHMARK_RUSTC").ok(),
            "os": std::env::consts::OS,
            "arch": std::env::consts::ARCH,
            "logical_cpus": std::thread::available_parallelism()?.get(),
            "profile": "release",
            "precompiled_fixture": true,
            "warmup_per_workload": WARMUP,
            "limit_ns": LIMIT_NS,
            "workloads": reports,
        })
    );
    if exceeded {
        return Err(
            "At least one Wasm hook call exceeded 5 ms or was interrupted by its deadline".into(),
        );
    }
    Ok(())
}
