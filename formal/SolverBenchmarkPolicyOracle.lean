import Lean.Data.Json
import StaffMatchingSpec.SolverBenchmarkPolicy

namespace SolverBenchmarkPolicyOracle

open Lean StaffMatchingSpec.SolverBenchmarkPolicy

def syntheticCommit : String := "1111111111111111111111111111111111111111"

private def accepted : BenchmarkObservation := {
  commit_matches := true
  logical_cpus := 8
  rayon_threads := 8
  profile := "release"
  database := false
  plugins := false
  staff := 10000
  jobs := 1000
  components := 1
  eligible_edges := 25000
  retained_edges := 25000
  assigned_pairs := 2000
  total_utility_bp := 19999000
  expected_utility_bp := 19999000
  optimality_scope := "all_eligible_candidates"
  samples_us := 2000000 :: List.replicate 29 1799999
  p95_us := 1799999
}

private def cases : List (String × BenchmarkObservation) :=
  let p := accepted
  [
    ("passing_with_slow_tail", p),
    ("passing_rank_exactly_95", { p with
      samples_us := 2000000 :: List.replicate 95 1799999 ++ List.replicate 4 2000000 }),
    ("passing_minimum_positive_latency", { p with
      samples_us := List.replicate 30 1, p95_us := 1 }),
    ("stale_commit", { p with commit_matches := false }),
    ("wrong_worker_cpus", { p with logical_cpus := 16 }),
    ("wrong_rayon_threads", { p with rayon_threads := 4 }),
    ("not_release", { p with profile := "debug" }),
    ("uses_database", { p with database := true }),
    ("uses_plugins", { p with plugins := true }),
    ("wrong_staff_count", { p with staff := 9999 }),
    ("wrong_job_count", { p with jobs := 1001 }),
    ("disconnected_workload", { p with components := 2 }),
    ("wrong_edge_count_without_pruning", { p with eligible_edges := 25001, retained_edges := 25001 }),
    ("pruned_workload", { p with retained_edges := 24999 }),
    ("wrong_assignment_count", { p with assigned_pairs := 1999 }),
    ("wrong_optimum_even_if_expected", { p with total_utility_bp := 19998999, expected_utility_bp := 19998999 }),
    ("wrong_expected_utility", { p with expected_utility_bp := 19998999 }),
    ("only_retained_candidate_optimality", { p with optimality_scope := "retained_candidates" }),
    ("too_few_samples", { p with samples_us := List.replicate 29 1799999 }),
    ("zero_sample", { p with samples_us := 0 :: List.replicate 29 1799999 }),
    ("negative_sample", { p with samples_us := -1 :: List.replicate 29 1799999 }),
    ("reported_percentile_does_not_match", { p with p95_us := 1799998 }),
    ("latency_equals_limit", { p with
      samples_us := 2000000 :: List.replicate 29 1800000, p95_us := 1800000 }),
    ("latency_above_limit", { p with
      samples_us := 2000000 :: List.replicate 29 1800001, p95_us := 1800001 }),
    ("rank_rounds_up", { p with
      samples_us := 2000000 :: List.replicate 29 1799999 ++ [1800000] })
  ]

private def report (o : BenchmarkObservation) : Json :=
  let outcome := Json.mkObj [
    ("components", toJson o.components), ("eligible_edges", toJson o.eligible_edges),
    ("retained_edges", toJson o.retained_edges), ("assigned_pairs", toJson o.assigned_pairs),
    ("total_utility_bp", toJson o.total_utility_bp), ("expected_utility_bp", toJson o.expected_utility_bp),
    ("optimality_scope", toJson o.optimality_scope)]
  let workload := Json.mkObj [
    ("samples_us", toJson o.samples_us), ("p95_us", toJson o.p95_us), ("outcome", outcome)]
  Json.mkObj [
    ("commit", toJson (if o.commit_matches then syntheticCommit else "2222222222222222222222222222222222222222")),
    ("profile", toJson o.profile), ("logical_cpus", toJson o.logical_cpus),
    ("rayon_threads", toJson o.rayon_threads), ("database", toJson o.database), ("plugins", toJson o.plugins),
    ("staff", toJson o.staff), ("jobs", toJson o.jobs),
    ("workloads", Json.mkObj [("connected_exact_kernel", workload)])]

/-- Synthetic differential vectors consumed as `verifySolverBenchmark(test.report, commit)`. -/
def json : Json :=
  Json.mkObj [
    ("commit", toJson syntheticCommit),
    ("cases", toJson (cases.map fun (name, o) => Json.mkObj [
      ("name", toJson name), ("report", report o), ("allowed", toJson (benchmarkPasses o))]))]

def main : IO Unit :=
  IO.println json.compress

end SolverBenchmarkPolicyOracle
