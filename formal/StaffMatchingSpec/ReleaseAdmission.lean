import Std

namespace StaffMatchingSpec.ReleaseAdmission

structure Evidence where
  signature_valid : Bool
  subject_matches : Bool
  artifact_matches : Bool
  fresh : Bool
  proof_passed : Bool
  coverage : Bool
  load : Bool
  load_source_matches : Bool
  load_evaluations_match : Bool
  stamp : Bool
  pitr : Bool
  horizondb : Bool
  horizondb_source_matches : Bool
  prerequisites : Bool
  fabric_scan_matches : Bool
  fabric_cohorts_match : Bool
  fabric_causal_matches : Bool

/-- The verifier supplies observations: a valid signature, an exact signed subject,
    a matching artifact digest, a fresh signed window, required proof and implementation
    coverage, and each report's verdict. This policy only combines them. -/
def admits (e : Evidence) : Bool :=
  e.signature_valid && e.subject_matches && e.artifact_matches && e.fresh && e.proof_passed &&
    e.coverage && e.load && e.load_source_matches && e.load_evaluations_match && e.stamp && e.pitr && e.horizondb &&
    e.horizondb_source_matches && e.prerequisites && e.fabric_scan_matches && e.fabric_cohorts_match &&
    e.fabric_causal_matches

theorem admission_iff (e : Evidence) :
    admits e = true ↔
      e.signature_valid = true ∧ e.subject_matches = true ∧ e.artifact_matches = true ∧ e.fresh = true ∧
      e.proof_passed = true ∧ e.coverage = true ∧ e.load = true ∧ e.load_source_matches = true ∧
      e.load_evaluations_match = true ∧ e.stamp = true ∧
      e.pitr = true ∧ e.horizondb = true ∧ e.horizondb_source_matches = true ∧ e.prerequisites = true ∧
      e.fabric_scan_matches = true ∧ e.fabric_cohorts_match = true ∧ e.fabric_causal_matches = true := by
  simp [admits, Bool.and_eq_true, and_assoc]

theorem rejects_iff_any_missing (e : Evidence) :
    admits e = false ↔
      e.signature_valid = false ∨ e.subject_matches = false ∨ e.artifact_matches = false ∨ e.fresh = false ∨
      e.proof_passed = false ∨ e.coverage = false ∨ e.load = false ∨ e.load_source_matches = false ∨
      e.load_evaluations_match = false ∨ e.stamp = false ∨
      e.pitr = false ∨ e.horizondb = false ∨ e.horizondb_source_matches = false ∨ e.prerequisites = false ∨
      e.fabric_scan_matches = false ∨ e.fabric_cohorts_match = false ∨ e.fabric_causal_matches = false := by
  simp only [admits, Bool.and_eq_false_iff, or_assoc]

def releasePasses (e : Evidence) (hostedLeanPassed : Bool) : Bool :=
  admits e && hostedLeanPassed

theorem release_passes_iff (e : Evidence) (hostedLeanPassed : Bool) :
    releasePasses e hostedLeanPassed = true ↔ admits e = true ∧ hostedLeanPassed = true := by
  simp [releasePasses, Bool.and_eq_true]

structure HostedLeanObservation where
  main_matches : Bool
  active_strict_rule : Bool
  bypass_absent : Bool
  workflow_active : Bool
  exact_run_scope : Bool
  workflow_passed : Bool
  job_passed : Bool
  proof_steps_passed : Bool
  check_run_matches : Bool
  main_stable : Bool
  active_rule_stable : Bool
  bypass_absent_stable : Bool

def hostedLeanPasses (o : HostedLeanObservation) : Bool :=
  o.main_matches && o.active_strict_rule && o.bypass_absent && o.workflow_active &&
    o.exact_run_scope && o.workflow_passed && o.job_passed && o.proof_steps_passed &&
    o.check_run_matches && o.main_stable && o.active_rule_stable && o.bypass_absent_stable

theorem hosted_lean_passes_iff (o : HostedLeanObservation) :
    hostedLeanPasses o = true ↔
      o.main_matches = true ∧ o.active_strict_rule = true ∧ o.bypass_absent = true ∧
      o.workflow_active = true ∧ o.exact_run_scope = true ∧ o.workflow_passed = true ∧
      o.job_passed = true ∧       o.proof_steps_passed = true ∧ o.check_run_matches = true ∧ o.main_stable = true ∧
      o.active_rule_stable = true ∧ o.bypass_absent_stable = true := by
  simp [hostedLeanPasses, Bool.and_eq_true, and_assoc]

structure LoadObservation where
  search_p95_us : Nat
  batch_max_us : Nat
  requests : Nat
  errors : Nat

/-- Search uses p95 and batch uses the worst sample; compare the strict 0.01% error-rate target exactly. -/
def loadPasses (o : LoadObservation) : Bool :=
  decide (0 < o.search_p95_us ∧ o.search_p95_us < 120000 ∧
    0 < o.batch_max_us ∧ o.batch_max_us < 1800000 ∧
    0 < o.requests ∧ o.errors ≤ o.requests ∧ o.errors * 10000 < o.requests)

theorem load_passes_iff (o : LoadObservation) :
    loadPasses o = true ↔
      0 < o.search_p95_us ∧ o.search_p95_us < 120000 ∧
      0 < o.batch_max_us ∧ o.batch_max_us < 1800000 ∧
      0 < o.requests ∧ o.errors ≤ o.requests ∧ o.errors * 10000 < o.requests := by
  simp [loadPasses]

structure LoadSourceRow where
  started_ms : Nat
  elapsed_ms : Nat
  label : String
  success : Bool

structure LoadSourceBatchMark where
  started_ms : Nat
  elapsed_ms : Nat
  candidate_staff : Nat

structure LoadSourceEngine where
  rows : List LoadSourceRow
  batch_marks : List LoadSourceBatchMark

structure LoadSourceReport where
  requests : Nat
  errors : Nat
  search_samples_us : List Nat
  batch_samples_us : List Nat
  batch_items : Nat

private def elapsedMicros (rows : List LoadSourceRow) (label : String) : List Nat :=
  (rows.filter (·.label == label)).map (·.elapsed_ms * 1000)

private def successfulSamples (rows : List LoadSourceRow) (label : String) : Nat :=
  (rows.filter fun row => row.label == label && row.success).length

private def successfulBatchTimes (rows : List LoadSourceRow) : List (Nat × Nat) :=
  (rows.filter fun row => row.label == "staffmatch-batch" && row.success).map
    fun row => (row.started_ms, row.elapsed_ms)

/-- The decoded engine exports are ordered by name. Each engine's successful
    batches match its worker marks, including multiplicity, while failed rows
    still contribute to the signed timings and error count. -/
def loadSourcePasses (engines : List LoadSourceEngine) (rawRun signedRun : String)
    (startMs endMs : Nat) (report : LoadSourceReport) : Bool :=
  let rows := engines.flatMap (·.rows)
  decide (rawRun = signedRun ∧
    500 ≤ successfulSamples rows "staffmatch-search" ∧
    30 ≤ successfulSamples rows "staffmatch-batch" ∧
    1 ≤ successfulSamples rows "staffmatch-evaluate" ∧
    (∀ row ∈ rows, startMs ≤ row.started_ms ∧ row.started_ms + row.elapsed_ms ≤ endMs) ∧
    report.requests = rows.length ∧ report.errors = (rows.filter (! ·.success)).length ∧
    report.search_samples_us = elapsedMicros rows "staffmatch-search" ∧
    report.batch_samples_us = elapsedMicros rows "staffmatch-batch" ∧
    (∀ engine ∈ engines,
      (successfulBatchTimes engine.rows).Perm (engine.batch_marks.map fun mark => (mark.started_ms, mark.elapsed_ms)) ∧
      (∀ mark ∈ engine.batch_marks, 10000 ≤ mark.candidate_staff ∧ mark.candidate_staff ≤ 25000)) ∧
    (engines.flatMap fun engine => engine.batch_marks.map (·.candidate_staff)).min? = some report.batch_items)

theorem load_source_passes_iff (engines : List LoadSourceEngine) (rawRun signedRun : String)
    (startMs endMs : Nat) (report : LoadSourceReport) :
    let rows := engines.flatMap (·.rows)
    loadSourcePasses engines rawRun signedRun startMs endMs report = true ↔
      rawRun = signedRun ∧
      500 ≤ (rows.filter fun row => row.label == "staffmatch-search" && row.success).length ∧
      30 ≤ (rows.filter fun row => row.label == "staffmatch-batch" && row.success).length ∧
      1 ≤ (rows.filter fun row => row.label == "staffmatch-evaluate" && row.success).length ∧
      (∀ row ∈ rows, startMs ≤ row.started_ms ∧ row.started_ms + row.elapsed_ms ≤ endMs) ∧
      report.requests = rows.length ∧ report.errors = (rows.filter (! ·.success)).length ∧
      report.search_samples_us = (rows.filter (·.label == "staffmatch-search")).map (·.elapsed_ms * 1000) ∧
      report.batch_samples_us = (rows.filter (·.label == "staffmatch-batch")).map (·.elapsed_ms * 1000) ∧
      (∀ engine ∈ engines,
        ((engine.rows.filter fun row => row.label == "staffmatch-batch" && row.success).map
          fun row => (row.started_ms, row.elapsed_ms)).Perm
            (engine.batch_marks.map fun mark => (mark.started_ms, mark.elapsed_ms)) ∧
        (∀ mark ∈ engine.batch_marks, 10000 ≤ mark.candidate_staff ∧ mark.candidate_staff ≤ 25000)) ∧
      (engines.flatMap fun engine => engine.batch_marks.map (·.candidate_staff)).min? = some report.batch_items := by
  simp [loadSourcePasses, successfulSamples, elapsedMicros, successfulBatchTimes]

def loadActorFixturePasses (rows : List (Nat × String)) : Bool :=
  decide (rows.map Prod.fst = List.range 500 ∧ (rows.map Prod.snd).Nodup)

theorem load_actor_fixture_passes_iff (rows : List (Nat × String)) :
    loadActorFixturePasses rows = true ↔
      rows.map Prod.fst = List.range 500 ∧ (rows.map Prod.snd).Nodup := by
  simp [loadActorFixturePasses]

structure LoadActorInterval where
  actor : Nat
  ready_ms : Nat
  ended_ms : Nat
  evaluation_started_ms : Nat
  evaluation_elapsed_ms : Nat

structure LoadWindowEngine where
  actors : List LoadActorInterval
  rows : List LoadSourceRow

private def loadWindowBatches (engine : LoadWindowEngine) : List LoadSourceRow :=
  engine.rows.filter (·.label == "staffmatch-batch")

private def operatorWindowEnginePasses (engine : LoadWindowEngine) : Prop :=
  let evaluations := engine.rows.filter (·.label == "staffmatch-evaluate")
  let batches := loadWindowBatches engine
  engine.actors.length = 100 ∧
    (∀ a ∈ engine.actors, a.actor < 500 ∧ 0 < a.evaluation_started_ms ∧
      a.evaluation_started_ms + a.evaluation_elapsed_ms ≤ a.ready_ms ∧ a.ready_ms < a.ended_ms) ∧
    (∀ r ∈ evaluations, r.success = true) ∧
    (evaluations.map fun r => (r.started_ms, r.elapsed_ms)).Perm
      (engine.actors.map fun a => (a.evaluation_started_ms, a.evaluation_elapsed_ms)) ∧
    (batches.isEmpty = false → engine.actors.any (·.actor == 0) = true) ∧
    (∀ p ∈ batches.zip (batches.drop 1), p.1.started_ms + p.1.elapsed_ms ≤ p.2.started_ms)

private instance (engine : LoadWindowEngine) : Decidable (operatorWindowEnginePasses engine) := by
  simp only [operatorWindowEnginePasses]
  infer_instance

/-- An unsigned qualification aid for the standard five-engine plan. This models
    exported intervals, not clock synchronization or the truth of the observations. -/
def loadOperatorWindowPasses (engines : List LoadWindowEngine) : Bool :=
  let actors := engines.flatMap (·.actors)
  let batches := engines.flatMap loadWindowBatches
  decide (engines.length = 5 ∧ (actors.map (·.actor)).Nodup ∧
    (∀ engine ∈ engines, operatorWindowEnginePasses engine) ∧
    500 ≤ successfulSamples (engines.flatMap (·.rows)) "staffmatch-search" ∧
    batches.length = 30 ∧ (∀ r ∈ batches, r.success = true) ∧
    (∀ a ∈ actors, ∀ r ∈ batches, a.ready_ms ≤ r.started_ms ∧ r.started_ms + r.elapsed_ms ≤ a.ended_ms))

theorem load_operator_window_covers_all_batches (engines : List LoadWindowEngine)
    (h : loadOperatorWindowPasses engines = true) :
    engines.length = 5 ∧ ((engines.flatMap (·.actors)).map (·.actor)).Nodup ∧
    (∀ engine ∈ engines, engine.actors.length = 100) ∧
    (engines.flatMap loadWindowBatches).length = 30 ∧
    (∀ a ∈ engines.flatMap (·.actors), ∀ r ∈ engines.flatMap loadWindowBatches,
      a.ready_ms ≤ r.started_ms ∧ r.started_ms + r.elapsed_ms ≤ a.ended_ms) := by
  simp only [loadOperatorWindowPasses, decide_eq_true_eq] at h
  exact ⟨h.1, h.2.1, fun engine he => (h.2.2.1 engine he).1, h.2.2.2.2.1, h.2.2.2.2.2.2⟩

structure LoadVerdictWitness where
  before_owner : Nat
  after_owner : Nat
  before_digest : Nat
  after_digest : Nat
  snapshot : Nat
  receipt_snapshot : Nat
  prior_exists : Bool
  verdict : String
  reason : String
  recorded_us : Option Nat
  receipt_us : Nat

/-- A decoded observation pair and its audited JMeter receipt for each fixture
    row. The collector's authenticity and the database clock are external. -/
def freshLoadVerdictsPass (sameTarget : Bool) (beforeUs afterUs : Nat)
    (rows : List LoadVerdictWitness) : Bool :=
  decide (sameTarget = true ∧ 0 < beforeUs ∧ beforeUs < afterUs ∧
    rows.length = 500 ∧ (rows.map (·.before_owner)).Nodup ∧ (rows.map (·.snapshot)).Nodup ∧
    (∀ r ∈ rows, r.before_owner = r.after_owner ∧ r.before_digest = r.after_digest ∧
      r.snapshot = r.receipt_snapshot ∧ r.prior_exists = false ∧
      r.verdict = "ACCEPT" ∧ r.reason = "VERIFIED_REQUIREMENTS" ∧
      r.recorded_us = some r.receipt_us ∧ beforeUs < r.receipt_us ∧ r.receipt_us ≤ afterUs))

theorem fresh_load_verdicts_bind_every_receipt (sameTarget : Bool) (beforeUs afterUs : Nat)
    (rows : List LoadVerdictWitness) (h : freshLoadVerdictsPass sameTarget beforeUs afterUs rows = true) :
    sameTarget = true ∧ rows.length = 500 ∧ (rows.map (·.before_owner)).Nodup ∧ (rows.map (·.snapshot)).Nodup ∧
    (∀ r ∈ rows, r.before_owner = r.after_owner ∧ r.before_digest = r.after_digest ∧
      r.snapshot = r.receipt_snapshot ∧ r.prior_exists = false ∧
      r.verdict = "ACCEPT" ∧ r.reason = "VERIFIED_REQUIREMENTS" ∧
      r.recorded_us = some r.receipt_us ∧ beforeUs < r.receipt_us ∧ r.receipt_us ≤ afterUs) := by
  simp only [freshLoadVerdictsPass, decide_eq_true_eq] at h
  exact ⟨h.1, h.2.2.2⟩

def loadEvaluationScopeMatches (startMs endMs beforeUs afterUs verified reported : Nat) : Bool :=
  decide (verified = reported ∧ startMs * 1000 ≤ beforeUs ∧ beforeUs < afterUs ∧ afterUs ≤ endMs * 1000)

theorem load_evaluation_scope_matches_iff (startMs endMs beforeUs afterUs verified reported : Nat) :
    loadEvaluationScopeMatches startMs endMs beforeUs afterUs verified reported = true ↔
      verified = reported ∧ startMs * 1000 ≤ beforeUs ∧ beforeUs < afterUs ∧ afterUs ≤ endMs * 1000 := by
  simp [loadEvaluationScopeMatches]

structure PitrObservation where
  restore_point_ms : Nat
  incident_ms : Nat
  resumed_ms : Nat
  expected_discrepancies : Nat
  quarantined_discrepancies : Nat
  unexpected_quarantines : Nat

/-- Check reported drill observations, not the provenance or completeness of the inventory. -/
def pitrPasses (o : PitrObservation) : Bool :=
  decide (o.restore_point_ms ≤ o.incident_ms ∧ o.incident_ms ≤ o.resumed_ms ∧
    o.incident_ms - o.restore_point_ms < 300000 ∧ o.resumed_ms - o.incident_ms < 1800000 ∧
    0 < o.expected_discrepancies ∧ o.quarantined_discrepancies = o.expected_discrepancies ∧
    o.unexpected_quarantines = 0)

theorem pitr_passes_iff (o : PitrObservation) :
    pitrPasses o = true ↔
      o.restore_point_ms ≤ o.incident_ms ∧ o.incident_ms ≤ o.resumed_ms ∧
      o.incident_ms - o.restore_point_ms < 300000 ∧ o.resumed_ms - o.incident_ms < 1800000 ∧
      0 < o.expected_discrepancies ∧ o.quarantined_discrepancies = o.expected_discrepancies ∧
      o.unexpected_quarantines = 0 := by
  simp [pitrPasses]

structure CoverageRatio where
  covered : Nat
  total : Nat
  minimum_percent : Nat

/-- Compare a reported fraction to its threshold without rounding. -/
def coveragePasses (o : CoverageRatio) : Bool :=
  decide (0 < o.total ∧ o.covered ≤ o.total ∧ o.covered * 100 ≥ o.total * o.minimum_percent)

theorem coverage_passes_iff (o : CoverageRatio) :
    coveragePasses o = true ↔
      0 < o.total ∧ o.covered ≤ o.total ∧ o.covered * 100 ≥ o.total * o.minimum_percent := by
  simp [coveragePasses]

structure StampObservation where
  source_mode : String
  target_mode : String
  physical_isolation_verified : Bool
  requests : Nat
  downtime_ms : Nat
  lost_transactions : Nat
  old_generation_writes : Nat
  fenced_writes : Nat

/-- Treat the physical isolation verdict as an observation, not a claim about the infrastructure. -/
def stampPasses (o : StampObservation) : Bool :=
  decide (o.source_mode = "shared_rls" ∧ o.target_mode = "deployment_stamp" ∧
    o.physical_isolation_verified = true ∧ 0 < o.requests ∧ o.downtime_ms = 0 ∧
    o.lost_transactions = 0 ∧ 0 < o.old_generation_writes ∧
    o.fenced_writes = o.old_generation_writes)

theorem stamp_passes_iff (o : StampObservation) :
    stampPasses o = true ↔
      o.source_mode = "shared_rls" ∧ o.target_mode = "deployment_stamp" ∧
      o.physical_isolation_verified = true ∧ 0 < o.requests ∧ o.downtime_ms = 0 ∧
      o.lost_transactions = 0 ∧ 0 < o.old_generation_writes ∧
      o.fenced_writes = o.old_generation_writes := by
  simp [stampPasses]

structure WindowObservation where
  start_ms : Nat
  end_ms : Nat
  now_ms : Nat

/-- Check the whole decoded measurement window; parsing and signature verification are separate. -/
def windowPasses (o : WindowObservation) : Bool :=
  decide (o.start_ms ≤ o.end_ms ∧ o.end_ms ≤ o.now_ms ∧ o.now_ms - o.start_ms ≤ 604800000)

theorem window_passes_iff (o : WindowObservation) :
    windowPasses o = true ↔
      o.start_ms ≤ o.end_ms ∧ o.end_ms ≤ o.now_ms ∧ o.now_ms - o.start_ms ≤ 604800000 := by
  simp [windowPasses]

def drillInWindow (startMs incidentMs resumedMs endMs : Nat) : Bool :=
  decide (startMs ≤ incidentMs ∧ incidentMs ≤ resumedMs ∧ resumedMs ≤ endMs)

theorem drill_in_window_iff (startMs incidentMs resumedMs endMs : Nat) :
    drillInWindow startMs incidentMs resumedMs endMs = true ↔
      startMs ≤ incidentMs ∧ incidentMs ≤ resumedMs ∧ resumedMs ≤ endMs := by
  simp [drillInWindow]

structure LoadWorkloadObservation where
  tool : String
  staff : Nat
  jobs : Nat
  concurrent_operators : Nat
  batch_items : Nat
  search_samples : Nat
  batch_samples : Nat

def loadWorkloadPasses (o : LoadWorkloadObservation) : Bool :=
  decide (o.tool = "Azure Load Testing" ∧ 100000 ≤ o.staff ∧ 20000 ≤ o.jobs ∧
    500 ≤ o.concurrent_operators ∧ 10000 ≤ o.batch_items ∧
    500 ≤ o.search_samples ∧ 30 ≤ o.batch_samples)

theorem load_workload_passes_iff (o : LoadWorkloadObservation) :
    loadWorkloadPasses o = true ↔
      o.tool = "Azure Load Testing" ∧ 100000 ≤ o.staff ∧ 20000 ≤ o.jobs ∧
      500 ≤ o.concurrent_operators ∧ 10000 ≤ o.batch_items ∧
      500 ≤ o.search_samples ∧ 30 ≤ o.batch_samples := by
  simp [loadWorkloadPasses]

/-- A permutation permits any report order but no missing, extra, or repeated system. -/
def pitrSystemsPasses (systems : List String) : Bool :=
  decide (systems.Perm ["control_plane", "horizondb", "blob", "onelake"])

theorem pitr_systems_passes_iff (systems : List String) :
    pitrSystemsPasses systems = true ↔
      systems.Perm ["control_plane", "horizondb", "blob", "onelake"] := by
  simp [pitrSystemsPasses]

structure HorizonDbObservation where
  cluster_state : String
  pool_state : String
  parameters_sync_status : String
  preloaded_libraries : List String
  schemas : List String
  all_candidate_mcmf_verified : Bool
  three_party_ledger_verified : Bool
  production_smoke_verified : Bool
  resource_hierarchy_verified : Bool
  cluster_name : String
  public_access : String
  connection_status : String
  endpoint_state : String
  endpoint_group_ids : List String
  private_endpoint_links_verified : Bool
  runtime_private_path_verified : Bool

/-- ARM validation supplies the normalized cluster name and both resource-binding verdicts. -/
def horizonDbPasses (o : HorizonDbObservation) : Bool :=
  decide (o.cluster_state = "Ready" ∧ o.pool_state = "Ready" ∧ o.parameters_sync_status = "InSync" ∧
    o.preloaded_libraries.Perm ["vector", "pg_search", "age", "postgis", "pg_durable", "azure_ai"] ∧
    o.schemas.Perm ["saas_control", "industry_master", "contract_finance", "matching_core", "pii_vault"] ∧
    o.all_candidate_mcmf_verified = true ∧ o.three_party_ledger_verified = true ∧
    o.production_smoke_verified = true ∧ o.resource_hierarchy_verified = true ∧
    o.public_access = "Disabled" ∧ o.connection_status = "Approved" ∧ o.endpoint_state = "Succeeded" ∧
    o.endpoint_group_ids = [o.cluster_name] ∧ o.private_endpoint_links_verified = true ∧
    o.runtime_private_path_verified = true)

theorem horizondb_passes_iff (o : HorizonDbObservation) :
    horizonDbPasses o = true ↔
      o.cluster_state = "Ready" ∧ o.pool_state = "Ready" ∧ o.parameters_sync_status = "InSync" ∧
      o.preloaded_libraries.Perm ["vector", "pg_search", "age", "postgis", "pg_durable", "azure_ai"] ∧
      o.schemas.Perm ["saas_control", "industry_master", "contract_finance", "matching_core", "pii_vault"] ∧
      o.all_candidate_mcmf_verified = true ∧ o.three_party_ledger_verified = true ∧
      o.production_smoke_verified = true ∧ o.resource_hierarchy_verified = true ∧
      o.public_access = "Disabled" ∧ o.connection_status = "Approved" ∧ o.endpoint_state = "Succeeded" ∧
      o.endpoint_group_ids = [o.cluster_name] ∧ o.private_endpoint_links_verified = true ∧
      o.runtime_private_path_verified = true := by
  simp [horizonDbPasses]

/-- The connection verdict is observed using certificate-verified TLS to the pinned address. -/
def horizonDbRuntimeProbePasses (expected : String) (resolved : List String)
    (connected : Bool) : Bool :=
  decide (resolved ≠ [] ∧ (∀ addr ∈ resolved, addr = expected) ∧ connected = true)

theorem horizondb_runtime_probe_passes_iff (expected : String) (resolved : List String)
    (connected : Bool) :
    horizonDbRuntimeProbePasses expected resolved connected = true ↔
      resolved ≠ [] ∧ (∀ addr ∈ resolved, addr = expected) ∧ connected = true := by
  simp [horizonDbRuntimeProbePasses]

structure WasmObservation where
  iterations : Nat
  crashes : Nat
  leaks : Nat
  over_budget_calls : Nat

def wasmPasses (o : WasmObservation) : Bool :=
  decide (1000000 ≤ o.iterations ∧ o.crashes = 0 ∧ o.leaks = 0 ∧ o.over_budget_calls = 0)

theorem wasm_passes_iff (o : WasmObservation) :
    wasmPasses o = true ↔
      1000000 ≤ o.iterations ∧ o.crashes = 0 ∧ o.leaks = 0 ∧ o.over_budget_calls = 0 := by
  simp [wasmPasses]

structure WasmFuzzObservation where
  iterations : Nat
  progress_iterations : Nat
  final_iterations : Nat
  exit_code : Nat
  complete_log : Bool
  diagnostic_seen : Bool

def wasmFuzzPasses (o : WasmFuzzObservation) : Bool :=
  decide (1000000 ≤ o.iterations ∧ o.progress_iterations = o.iterations ∧
    o.final_iterations = o.iterations ∧ o.exit_code = 0 ∧
    o.complete_log = true ∧ o.diagnostic_seen = false)

theorem wasm_fuzz_passes_iff (o : WasmFuzzObservation) :
    wasmFuzzPasses o = true ↔
      1000000 ≤ o.iterations ∧ o.progress_iterations = o.iterations ∧
      o.final_iterations = o.iterations ∧ o.exit_code = 0 ∧
      o.complete_log = true ∧ o.diagnostic_seen = false := by
  simp [wasmFuzzPasses]

structure WasmTimingObservation where
  samples_count : Nat
  observed_max_ns : Nat
  reported_max_ns : Nat
  observed_over_5ms : Nat
  reported_over_5ms : Nat
  deadline_exceeded_including_warmup : Nat

/-- Compare a workload's reported summary to the verifier's measurements from raw samples. -/
def wasmTimingPasses (o : WasmTimingObservation) : Bool :=
  decide (10000 ≤ o.samples_count ∧ o.samples_count ≤ 1000000 ∧
    o.reported_max_ns = o.observed_max_ns ∧ o.reported_over_5ms = o.observed_over_5ms ∧
    o.observed_max_ns ≤ 5000000 ∧ o.observed_over_5ms = 0 ∧
    o.deadline_exceeded_including_warmup = 0)

theorem wasm_timing_passes_iff (o : WasmTimingObservation) :
    wasmTimingPasses o = true ↔
      10000 ≤ o.samples_count ∧ o.samples_count ≤ 1000000 ∧
      o.reported_max_ns = o.observed_max_ns ∧ o.reported_over_5ms = o.observed_over_5ms ∧
      o.observed_max_ns ≤ 5000000 ∧ o.observed_over_5ms = 0 ∧
      o.deadline_exceeded_including_warmup = 0 := by
  simp [wasmTimingPasses]

structure CheckCounts where
  passed : Nat
  total : Nat

structure FabricObservation where
  partitions_total : Nat
  partitions_scanned : Nat
  pii_findings : Nat
  small_cohort_checks : CheckCounts
  isolation_checks : CheckCounts
  live_causal_checks : CheckCounts

def fabricPasses (o : FabricObservation) : Bool :=
  decide (0 < o.partitions_total ∧ o.partitions_scanned = o.partitions_total ∧ o.pii_findings = 0 ∧
    0 < o.small_cohort_checks.total ∧ o.small_cohort_checks.passed = o.small_cohort_checks.total ∧
    0 < o.isolation_checks.total ∧ o.isolation_checks.passed = o.isolation_checks.total ∧
    0 < o.live_causal_checks.total ∧ o.live_causal_checks.passed = o.live_causal_checks.total)

theorem fabric_passes_iff (o : FabricObservation) :
    fabricPasses o = true ↔
      0 < o.partitions_total ∧ o.partitions_scanned = o.partitions_total ∧ o.pii_findings = 0 ∧
      0 < o.small_cohort_checks.total ∧ o.small_cohort_checks.passed = o.small_cohort_checks.total ∧
      0 < o.isolation_checks.total ∧ o.isolation_checks.passed = o.isolation_checks.total ∧
      0 < o.live_causal_checks.total ∧ o.live_causal_checks.passed = o.live_causal_checks.total := by
  simp [fabricPasses]

def fabricScanMatches (commit scanCommit : String) (total scanned observed : Nat) : Bool :=
  decide (commit = scanCommit ∧ 0 < observed ∧ total = observed ∧ scanned = observed)

theorem fabric_scan_matches_iff (commit scanCommit : String) (total scanned observed : Nat) :
    fabricScanMatches commit scanCommit total scanned observed = true ↔
      commit = scanCommit ∧ 0 < observed ∧ total = observed ∧ scanned = observed := by
  simp [fabricScanMatches]

def fabricCohortsMatch (small isolation : CheckCounts) (observedSmall observedIsolation : Nat) : Bool :=
  decide (0 < observedSmall ∧ small.passed = observedSmall ∧ small.total = observedSmall ∧
    0 < observedIsolation ∧ isolation.passed = observedIsolation ∧ isolation.total = observedIsolation)

theorem fabric_cohorts_match_iff (small isolation : CheckCounts) (observedSmall observedIsolation : Nat) :
    fabricCohortsMatch small isolation observedSmall observedIsolation = true ↔
      0 < observedSmall ∧ small.passed = observedSmall ∧ small.total = observedSmall ∧
      0 < observedIsolation ∧ isolation.passed = observedIsolation ∧ isolation.total = observedIsolation := by
  simp [fabricCohortsMatch]

def fabricCausalMatches (checks : CheckCounts) (observed : Nat) : Bool :=
  decide (0 < observed ∧ checks.passed = observed ∧ checks.total = observed)

theorem fabric_causal_matches_iff (checks : CheckCounts) (observed : Nat) :
    fabricCausalMatches checks observed = true ↔
      0 < observed ∧ checks.passed = observed ∧ checks.total = observed := by
  simp [fabricCausalMatches]

end StaffMatchingSpec.ReleaseAdmission
