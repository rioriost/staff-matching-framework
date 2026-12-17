use serde_json::{json, Value};
use staff_matching_api_bff::demo::build_demo_dataset;
use staff_matching_domain::OperatorWeights;
use staff_matching_solver::{benchmark_parallel_mcmf, solve_tenant_global_matching};
use staff_matching_wasm_plugins::WasmPluginSandbox;
use std::time::Instant;

fn measure(samples: usize, mut run: impl FnMut() -> Value) -> Value {
    for _ in 0..3 {
        std::hint::black_box(run());
    }
    let mut measurements = Vec::with_capacity(samples);
    let mut previous = None;
    for _ in 0..samples {
        let start = Instant::now();
        let outcome = std::hint::black_box(run());
        measurements.push(start.elapsed().as_micros());
        if let Some(ref expected) = previous {
            assert_eq!(
                &outcome, expected,
                "Benchmark workload produced an inconsistent result"
            );
        } else {
            previous = Some(outcome);
        }
    }
    let mut ordered = measurements.clone();
    ordered.sort_unstable();
    json!({
        "p50_us": ordered[(50 * samples).div_ceil(100) - 1],
        "p95_us": ordered[(95 * samples).div_ceil(100) - 1],
        "p99_us": ordered[(99 * samples).div_ceil(100) - 1],
        "samples_us": measurements,
        "outcome": previous,
    })
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    if cfg!(debug_assertions) {
        return Err("Run the allocation benchmark with --release".into());
    }
    let samples = std::env::args()
        .nth(1)
        .map(|arg| arg.parse())
        .transpose()?
        .unwrap_or(30);
    if !(20..=1000).contains(&samples) {
        return Err("Choose a sample count between 20 and 1000".into());
    }
    let data = build_demo_dataset();
    let tenant = &data.jobs[0].tenant_id;
    let mut staff_template = data.staff[0].clone();
    staff_template.tenant_id.clone_from(tenant);
    staff_template.current_tenure_days_at_client.clear();
    staff_template.former_direct_employer_ids.clear();
    staff_template.prior_client_ids.clear();
    let staff: Vec<_> = (0..10_000)
        .map(|i| {
            let mut s = staff_template.clone();
            s.staff_id = format!("fixture-staff-{i:05}");
            s.home_station_code = format!("station-{i}");
            s
        })
        .collect();
    let jobs: Vec<_> = (0..1_000)
        .map(|i| {
            let mut j = data.jobs[0].clone();
            j.job_id = format!("fixture-job-{i:04}");
            j.headcount_limit = 2;
            j.required_qualifications.clear();
            j.distance_km_by_station.clear();
            for k in 0..6 {
                j.distance_km_by_station
                    .insert(format!("station-{}", i * 3 + k), 1.0 + k as f64 * 0.4);
            }
            j
        })
        .collect();
    let weights = OperatorWeights::default_for(tenant, "benchmark", "benchmark", 90.0);
    let sandbox = WasmPluginSandbox::new();
    let synthetic = measure(samples, || {
        let result = benchmark_parallel_mcmf(staff.len(), jobs.len());
        json!({"retained_edges": result.candidate_edges, "components": result.connected_components,
            "assigned_pairs": result.assigned_pairs, "total_utility": result.total_utility_score})
    });
    let overlapping = measure(samples, || {
        let result =
            solve_tenant_global_matching(tenant, &jobs, &staff, &weights, &[], &sandbox, &[]);
        json!({"eligible_edges":result.eligible_edges_before_pruning, "retained_edges": result.feasible_edges,
            "components": result.connected_components, "assigned_pairs": result.assignments.len(),
            "total_utility": result.total_utility_score, "optimality_scope": result.optimality_scope})
    });
    println!(
        "{}",
        serde_json::to_string_pretty(&json!({
            "commit": std::env::var("BENCHMARK_COMMIT").ok(),
            "rustc": std::env::var("BENCHMARK_RUSTC").ok(),
            "os": std::env::consts::OS, "arch": std::env::consts::ARCH,
            "logical_cpus": std::thread::available_parallelism()?.get(),
            "rayon_threads": rayon::current_num_threads(),
            "profile": "release", "fixture": "allocation-v1 (deterministic, no RNG)",
            "database": false, "plugins": false, "warmup": 3,
            "staff": staff.len(), "jobs": jobs.len(),
            "workloads": {"disconnected_kernel": synthetic, "overlapping_demo_pipeline": overlapping}
        }))?
    );
    Ok(())
}
