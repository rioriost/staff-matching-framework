use serde_json::{json, Value};
use staff_matching_api_bff::demo::build_demo_dataset;
use staff_matching_domain::OperatorWeights;
use staff_matching_solver::{
    benchmark_parallel_mcmf, decompose_bipartite_graph, solve_tenant_global_matching,
    solve_via_min_cost_max_flow, BipartiteCandidateEdge, OptimalityScope,
};
use staff_matching_wasm_plugins::WasmPluginSandbox;
use std::time::Instant;

const STAFF_COUNT: usize = 10_000;
const JOB_COUNT: usize = 1_000;
const STAFF_PER_JOB: usize = STAFF_COUNT / JOB_COUNT;
const HOME_OPTIMUM_BP: i64 = 9_999;
const NEXT_OPTIMUM_BP: i64 = 10_000;

fn measure<T>(
    samples: usize,
    mut run: impl FnMut() -> T,
    mut summarize: impl FnMut(T) -> Value,
) -> Value {
    for _ in 0..3 {
        std::hint::black_box(run());
    }
    let mut measurements = Vec::with_capacity(samples);
    let mut previous = None;
    for _ in 0..samples {
        let start = Instant::now();
        let result = std::hint::black_box(run());
        measurements.push(start.elapsed().as_micros());
        let outcome = summarize(result);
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

fn next_job(job_idx: usize) -> usize {
    (job_idx + 1) % JOB_COUNT
}

fn connected_exact_kernel(samples: usize) -> Value {
    let mut edges = Vec::with_capacity(25_000);
    for staff_idx in 0..STAFF_COUNT {
        let job_idx = staff_idx / STAFF_PER_JOB;
        let position = staff_idx % STAFF_PER_JOB;
        edges.push(BipartiteCandidateEdge {
            staff_idx,
            job_idx,
            score_bp: if position == 0 {
                HOME_OPTIMUM_BP
            } else {
                6_000 + job_idx as i64
            },
        });
        edges.push(BipartiteCandidateEdge {
            staff_idx,
            job_idx: next_job(job_idx),
            score_bp: if position == 1 {
                NEXT_OPTIMUM_BP
            } else {
                7_000 + job_idx as i64
            },
        });
        if position < STAFF_PER_JOB / 2 {
            edges.push(BipartiteCandidateEdge {
                staff_idx,
                job_idx: (job_idx + 2 + staff_idx % (JOB_COUNT - 2)) % JOB_COUNT,
                score_bp: 8_000 + job_idx as i64,
            });
        }
    }

    // The two highest-scoring edges into each job use distinct staff across all jobs.
    let expected_pairs: Vec<_> = (0..JOB_COUNT)
        .flat_map(|job_idx| {
            let staff_idx = job_idx * STAFF_PER_JOB;
            [
                (staff_idx, job_idx, HOME_OPTIMUM_BP),
                (staff_idx + 1, next_job(job_idx), NEXT_OPTIMUM_BP),
            ]
        })
        .collect();
    let expected_utility_bp = JOB_COUNT as i64 * (HOME_OPTIMUM_BP + NEXT_OPTIMUM_BP);
    let job_caps = vec![2; JOB_COUNT];
    measure(
        samples,
        || {
            let components = decompose_bipartite_graph(STAFF_COUNT, &job_caps, &edges);
            let [component] = components.as_slice() else {
                panic!("Exact benchmark must form one connected component");
            };
            let result = solve_via_min_cost_max_flow(component);
            (components, result)
        },
        |(components, (mut pairs, utility_bp))| {
            let component = &components[0];
            assert_eq!(component.local_edges.len(), edges.len());
            assert_eq!(component.global_staff_indices.len(), STAFF_COUNT);
            assert_eq!(component.global_job_indices.len(), JOB_COUNT);
            pairs.sort_unstable();
            assert_eq!(pairs, expected_pairs, "Exact benchmark assignments");
            assert_eq!(utility_bp, expected_utility_bp, "Exact benchmark utility");
            json!({
                "eligible_edges": edges.len(),
                "retained_edges": component.local_edges.len(),
                "components": components.len(),
                "assigned_pairs": pairs.len(),
                "total_utility_bp": utility_bp,
                "expected_utility_bp": expected_utility_bp,
                "optimality_scope": OptimalityScope::AllEligibleCandidates
            })
        },
    )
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
    let staff: Vec<_> = (0..STAFF_COUNT)
        .map(|i| {
            let mut s = staff_template.clone();
            s.staff_id = format!("fixture-staff-{i:05}");
            s.home_station_code = format!("station-{i}");
            s
        })
        .collect();
    let jobs: Vec<_> = (0..JOB_COUNT)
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
    let synthetic = measure(
        samples,
        || benchmark_parallel_mcmf(staff.len(), jobs.len()),
        |result| {
            json!({"retained_edges": result.candidate_edges, "components": result.connected_components,
            "assigned_pairs": result.assigned_pairs, "total_utility": result.total_utility_score})
        },
    );
    let connected = connected_exact_kernel(samples);
    let overlapping = measure(
        samples,
        || solve_tenant_global_matching(tenant, &jobs, &staff, &weights, &[], &sandbox, &[]),
        |result| {
            json!({"eligible_edges":result.eligible_edges_before_pruning, "retained_edges": result.feasible_edges,
            "components": result.connected_components, "assigned_pairs": result.assignments.len(),
            "total_utility": result.total_utility_score, "optimality_scope": result.optimality_scope})
        },
    );
    println!(
        "{}",
        serde_json::to_string_pretty(&json!({
            "commit": std::env::var("BENCHMARK_COMMIT").ok(),
            "rustc": std::env::var("BENCHMARK_RUSTC").ok(),
            "os": std::env::consts::OS, "arch": std::env::consts::ARCH,
            "logical_cpus": std::thread::available_parallelism()?.get(),
            "rayon_threads": rayon::current_num_threads(),
            "profile": "release", "fixture": "allocation-v2 (deterministic, no RNG)",
            "database": false, "plugins": false, "warmup": 3,
            "staff": staff.len(), "jobs": jobs.len(),
            "workloads": {"disconnected_kernel": synthetic, "connected_exact_kernel": connected,
                "overlapping_demo_pipeline": overlapping}
        }))?
    );
    Ok(())
}
