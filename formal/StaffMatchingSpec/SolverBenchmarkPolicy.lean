import Std

namespace StaffMatchingSpec.SolverBenchmarkPolicy

/-- Decoded G3-4 observations. JSON shape, sample representation, and commit syntax
    are checked by the native verifier; equality with the candidate commit is an observation. -/
structure BenchmarkObservation where
  commit_matches : Bool
  logical_cpus : Nat
  rayon_threads : Nat
  profile : String
  database : Bool
  plugins : Bool
  staff : Nat
  jobs : Nat
  components : Nat
  eligible_edges : Nat
  retained_edges : Nat
  assigned_pairs : Nat
  total_utility_bp : Nat
  expected_utility_bp : Nat
  optimality_scope : String
  samples_us : List Int
  p95_us : Int

/-- One-based nearest rank, with the ceiling of `95 * count / 100`. -/
def nearestRank95 (count : Nat) : Nat :=
  (95 * count + 99) / 100

def observedP95 (samples : List Int) : Option Int :=
  (samples.mergeSort fun a b => decide (a ≤ b))[nearestRank95 samples.length - 1]?

def benchmarkPasses (o : BenchmarkObservation) : Bool :=
  decide (o.commit_matches = true ∧ o.logical_cpus = 8 ∧ o.rayon_threads = 8 ∧
    o.profile = "release" ∧ o.database = false ∧ o.plugins = false ∧
    o.staff = 10000 ∧ o.jobs = 1000 ∧ o.components = 1 ∧ o.eligible_edges = 25000 ∧
    o.retained_edges = o.eligible_edges ∧ o.assigned_pairs = 2000 ∧
    o.total_utility_bp = 19999000 ∧ o.expected_utility_bp = o.total_utility_bp ∧
    o.optimality_scope = "all_eligible_candidates" ∧ 30 ≤ o.samples_us.length) &&
  o.samples_us.all (fun sample => decide (0 < sample)) &&
  decide (observedP95 o.samples_us = some o.p95_us ∧ o.p95_us < 1800000)

theorem benchmark_passes_iff (o : BenchmarkObservation) :
    benchmarkPasses o = true ↔
      o.commit_matches = true ∧ o.logical_cpus = 8 ∧ o.rayon_threads = 8 ∧
      o.profile = "release" ∧ o.database = false ∧ o.plugins = false ∧
      o.staff = 10000 ∧ o.jobs = 1000 ∧ o.components = 1 ∧ o.eligible_edges = 25000 ∧
      o.retained_edges = o.eligible_edges ∧ o.assigned_pairs = 2000 ∧
      o.total_utility_bp = 19999000 ∧ o.expected_utility_bp = o.total_utility_bp ∧
      o.optimality_scope = "all_eligible_candidates" ∧ 30 ≤ o.samples_us.length ∧
      (∀ sample ∈ o.samples_us, 0 < sample) ∧
      observedP95 o.samples_us = some o.p95_us ∧ o.p95_us < 1800000 := by
  simp [benchmarkPasses, List.all_eq_true, and_assoc]

theorem nearest_rank_in_bounds {count : Nat} (nonempty : 0 < count) :
    0 < nearestRank95 count ∧ nearestRank95 count ≤ count := by
  unfold nearestRank95
  omega

theorem observed_p95_mem {samples : List Int} {measured : Int}
    (observed : observedP95 samples = some measured) : measured ∈ samples := by
  unfold observedP95 at observed
  exact List.mem_mergeSort.mp (List.mem_of_getElem? observed)

theorem observed_p95_positive {samples : List Int} {measured : Int}
    (positive : ∀ sample ∈ samples, 0 < sample)
    (observed : observedP95 samples = some measured) : 0 < measured :=
  positive measured (observed_p95_mem observed)

end StaffMatchingSpec.SolverBenchmarkPolicy
