import Lean.Data.Json
import MutationGateOracle
import StaffMatchingSpec.ReleaseAdmission
import SolverBenchmarkPolicyOracle

namespace ReleaseAdmissionOracle

open Lean StaffMatchingSpec.ReleaseAdmission

private def evidenceObservations : List Evidence :=
  let pass : Evidence := {
    signature_valid := true, subject_matches := true, artifact_matches := true, fresh := true, proof_passed := true,
    coverage := true, load := true, load_source_matches := true, load_evaluations_match := true,
    stamp := true, pitr := true, horizondb := true,
    horizondb_source_matches := true,
    prerequisites := true, fabric_scan_matches := true, fabric_cohorts_match := true, fabric_causal_matches := true
  }
  [
    pass, { pass with signature_valid := false }, { pass with subject_matches := false },
    { pass with artifact_matches := false },
    { pass with fresh := false }, { pass with proof_passed := false },
    { pass with coverage := false }, { pass with load := false }, { pass with load_source_matches := false },
    { pass with load_evaluations_match := false }, { pass with stamp := false },
    { pass with pitr := false }, { pass with horizondb := false }, { pass with horizondb_source_matches := false },
    { pass with prerequisites := false }, { pass with fabric_scan_matches := false },
    { pass with fabric_cohorts_match := false }, { pass with fabric_causal_matches := false }]

private def evidenceFields (e : Evidence) : List (String × Json) :=
  [
    ("signature_valid", toJson e.signature_valid), ("subject_matches", toJson e.subject_matches),
    ("artifact_matches", toJson e.artifact_matches),
    ("fresh", toJson e.fresh), ("proof_passed", toJson e.proof_passed),
    ("coverage", toJson e.coverage), ("load", toJson e.load), ("stamp", toJson e.stamp),
    ("load_source_matches", toJson e.load_source_matches), ("load_evaluations_match", toJson e.load_evaluations_match),
    ("pitr", toJson e.pitr), ("horizondb", toJson e.horizondb), ("prerequisites", toJson e.prerequisites),
    ("horizondb_source_matches", toJson e.horizondb_source_matches), ("fabric_scan_matches", toJson e.fabric_scan_matches),
    ("fabric_cohorts_match", toJson e.fabric_cohorts_match), ("fabric_causal_matches", toJson e.fabric_causal_matches)]

private def admissionCases : List Json :=
  evidenceObservations.map fun e => Json.mkObj (evidenceFields e ++ [("allowed", toJson (admits e))])

private def releaseCases : List Json :=
  evidenceObservations.flatMap fun e =>
    [true, false].map fun hosted => Json.mkObj (evidenceFields e ++ [
      ("hosted_lean_passed", toJson hosted), ("allowed", toJson (releasePasses e hosted))])

private def hostedLeanCases : List Json :=
  let pass : HostedLeanObservation := ⟨true, true, true, true, true, true, true, true, true, true, true, true⟩
  let cases := [pass, { pass with main_matches := false }, { pass with active_strict_rule := false },
    { pass with bypass_absent := false }, { pass with workflow_active := false }, { pass with exact_run_scope := false },
    { pass with workflow_passed := false }, { pass with job_passed := false },
    { pass with proof_steps_passed := false }, { pass with check_run_matches := false }, { pass with main_stable := false },
    { pass with active_rule_stable := false }, { pass with bypass_absent_stable := false }]
  cases.map fun o => Json.mkObj [
    ("main_matches", toJson o.main_matches), ("active_strict_rule", toJson o.active_strict_rule),
    ("bypass_absent", toJson o.bypass_absent), ("workflow_active", toJson o.workflow_active),
    ("exact_run_scope", toJson o.exact_run_scope), ("workflow_passed", toJson o.workflow_passed),
    ("job_passed", toJson o.job_passed), ("proof_steps_passed", toJson o.proof_steps_passed),
    ("check_run_matches", toJson o.check_run_matches),
    ("main_stable", toJson o.main_stable), ("active_rule_stable", toJson o.active_rule_stable),
    ("bypass_absent_stable", toJson o.bypass_absent_stable), ("allowed", toJson (hostedLeanPasses o))]

private def loadCases : List Json :=
  let pass : LoadObservation := {
    search_p95_us := 100000, batch_max_us := 1500000, requests := 20000, errors := 1
  }
  let cases := [pass] ++
    ([0, 1, 119999, 120000, 120001].map fun n => { pass with search_p95_us := n }) ++
    ([0, 1, 1799999, 1800000, 1800001].map fun n => { pass with batch_max_us := n }) ++
    ([9999, 10000, 10001].map fun n => { pass with requests := n }) ++ [
      { pass with requests := 0, errors := 0 },
      { pass with requests := 1, errors := 0 },
      { pass with requests := 1, errors := 1 },
      { pass with requests := 1, errors := 2 }]
  cases.map fun o => Json.mkObj [
    ("search_p95_us", toJson o.search_p95_us), ("batch_max_us", toJson o.batch_max_us),
    ("requests", toJson o.requests), ("errors", toJson o.errors),
    ("allowed", toJson (loadPasses o))]

private def loadSourceEngineJson (engine : LoadSourceEngine) : Json :=
  Json.mkObj [
    ("rows", toJson (engine.rows.map fun row => Json.mkObj [
      ("started_ms", toJson row.started_ms), ("elapsed_ms", toJson row.elapsed_ms),
      ("label", toJson row.label), ("success", toJson row.success)])),
    ("batch_marks", toJson (engine.batch_marks.map fun mark => Json.mkObj [
      ("started_ms", toJson mark.started_ms), ("elapsed_ms", toJson mark.elapsed_ms),
      ("candidate_staff", toJson mark.candidate_staff)]))]

private def loadSourceCases : List Json :=
  let search : LoadSourceRow := ⟨1000, 12, "staffmatch-search", true⟩
  let firstBatchRows : List LoadSourceRow :=
    [⟨1004, 22, "staffmatch-batch", true⟩, ⟨1002, 23, "staffmatch-batch", true⟩]
  let maxMark : LoadSourceBatchMark := ⟨1004, 22, 25000⟩
  let midMark : LoadSourceBatchMark := ⟨1002, 23, 17000⟩
  let repeatedMark : LoadSourceBatchMark := ⟨1003, 23, 10000⟩
  let first : LoadSourceEngine := ⟨search :: firstBatchRows, [midMark, maxMark]⟩
  let searchTail : List LoadSourceRow := List.replicate 498 ⟨1001, 12, "staffmatch-search", true⟩
  let second : LoadSourceEngine := {
    rows := [⟨1001, 14, "staffmatch-search", true⟩] ++ searchTail ++
      [⟨1002, 7, "staffmatch-evaluate", true⟩] ++ List.replicate 28 ⟨1003, 23, "staffmatch-batch", true⟩
    batch_marks := List.replicate 28 repeatedMark
  }
  let engines := [first, second]
  let searchTimingTail := List.replicate searchTail.length 12000
  let batchTimingTail := List.replicate second.batch_marks.length 23000
  let report : LoadSourceReport := ⟨531, 0, [12000, 14000] ++ searchTimingTail, [22000, 23000] ++ batchTimingTail, 10000⟩
  let fail (engine : LoadSourceEngine) (index : Nat) :=
    { engine with rows := engine.rows.modify (fun row => { row with success := false }) index }
  let missingDuplicate := { second with batch_marks := second.batch_marks.drop 1 }
  let failBatch := fail missingDuplicate (searchTail.length + 2)
  let singleErrorReport := { report with errors := 1 }
  let mixed := { second with rows := second.rows ++ [
    ⟨1010, 19, "staffmatch-search", false⟩, ⟨1010, 20, "staffmatch-batch", false⟩,
    ⟨1010, 12, "staffmatch-evaluate", false⟩] }
  let mixedReport : LoadSourceReport := ⟨534, 3, report.search_samples_us ++ [19000],
    report.batch_samples_us ++ [20000], report.batch_items⟩
  let aboveMin := { second with batch_marks := List.replicate 28 { repeatedMark with candidate_staff := 12000 } }
  -- These still match globally: only the engine assignment of the two marks has changed.
  let crossed := [{ first with batch_marks := [repeatedMark, maxMark] },
    { missingDuplicate with batch_marks := midMark :: missingDuplicate.batch_marks }]
  let searchOnly : LoadSourceEngine := ⟨[search], []⟩
  let combinedBatches : LoadSourceEngine := ⟨firstBatchRows ++ second.rows, first.batch_marks ++ second.batch_marks⟩
  let run := "synthetic/load"
  let cases : List (List LoadSourceEngine × String × Nat × Nat × LoadSourceReport) := [
    (engines, run, 1000, 1026, report), (engines, run, 900, 1100, report),
    ([fail first 0, second], run, 1000, 1026, singleErrorReport),
    ([first, failBatch], run, 1000, 1026, singleErrorReport),
    ([first, fail second (searchTail.length + 1)], run, 1000, 1026, singleErrorReport),
    ([first, mixed], run, 1000, 1030, mixedReport),
    (engines, "synthetic/other", 1000, 1026, report),
    (engines, run, 1001, 1026, report), (engines, run, 1000, 1025, report),
    ([first, mixed], run, 1000, 1029, mixedReport),
    (engines, run, 1000, 1026, { report with requests := 532 }),
    ([first, mixed], run, 1000, 1030, { mixedReport with errors := 0 }),
    (engines, run, 1000, 1026, { report with search_samples_us := [14000, 12000] ++ searchTimingTail }),
    ([first, mixed], run, 1000, 1030, { mixedReport with search_samples_us := report.search_samples_us }),
    (engines, run, 1000, 1026, { report with batch_samples_us := [23000, 22000] ++ batchTimingTail }),
    ([first, mixed], run, 1000, 1030, { mixedReport with batch_samples_us := report.batch_samples_us }),
    ([first, missingDuplicate], run, 1000, 1026, report),
    ([first, { second with batch_marks := repeatedMark :: second.batch_marks }], run, 1000, 1026, report),
    ([{ first with batch_marks := [midMark, { maxMark with elapsed_ms := 21 }] }, second], run, 1000, 1026, report),
    (crossed, run, 1000, 1026, report),
    ([first, { missingDuplicate with batch_marks :=
      { repeatedMark with candidate_staff := 9999 } :: missingDuplicate.batch_marks }],
      run, 1000, 1026, { report with batch_items := 9999 }),
    ([{ first with batch_marks := [midMark, { maxMark with candidate_staff := 25001 }] }, second],
      run, 1000, 1026, report),
    (engines, run, 1000, 1026, { report with batch_items := 17000 }),
    ([first, aboveMin], run, 1000, 1026, report),
    ([first, aboveMin], run, 1000, 1026, { report with batch_items := 12000 }),
    ([first, { mixed with batch_marks := mixed.batch_marks ++ [⟨1010, 20, 10000⟩] }], run, 1000, 1030, mixedReport),
    ([searchOnly, combinedBatches], run, 1000, 1026, report),
    ([{ first with batch_marks := [{ midMark with elapsed_ms := maxMark.elapsed_ms },
      { maxMark with elapsed_ms := midMark.elapsed_ms }] }, second], run, 1000, 1030, report)]
  cases.map fun (actual, signedRun, startMs, endMs, signed) => Json.mkObj [
    ("engines", toJson (actual.map loadSourceEngineJson)),
    ("raw_run", toJson run), ("signed_run", toJson signedRun), ("start", toJson startMs), ("end", toJson endMs),
    ("report", Json.mkObj [
      ("requests", toJson signed.requests), ("errors", toJson signed.errors), ("batch_items", toJson signed.batch_items),
      ("search_samples_us", toJson signed.search_samples_us), ("batch_samples_us", toJson signed.batch_samples_us)]),
    ("allowed", toJson (loadSourcePasses actual run signedRun startMs endMs signed))]

private def loadActorFixtureCases : List Json :=
  let rows := (List.range 500).map fun n =>
    (n, s!"be000000-0000-4000-8000-000000000{n / 100}{n / 10 % 10}{n % 10}")
  [rows, rows.take 499, rows.reverse, rows ++ rows.take 1,
    rows.modify (fun (_, id) => (499, id)) 0,
    rows.modify (fun (actor, _) => (actor, "be000000-0000-4000-8000-000000000001")) 0]
    |>.map fun r => Json.mkObj [("rows", toJson r), ("allowed", toJson (loadActorFixturePasses r))]

private def loadWindowCases : List Json :=
  let batchRows : List LoadSourceRow :=
    (List.range 30).map fun n => ⟨2000 + n * 10, 5, "staffmatch-batch", true⟩
  let base : List LoadWindowEngine := (List.range 5).map fun shard =>
    let actors : List LoadActorInterval := (List.range 100).map fun i =>
      ⟨shard * 100 + i, 2000, 2295, 1000 + shard, 15⟩
    let evaluations : List LoadSourceRow := actors.map fun a =>
      ⟨a.evaluation_started_ms, a.evaluation_elapsed_ms, "staffmatch-evaluate", true⟩
    let searches : List LoadSourceRow := actors.map fun _ => ⟨2010, 5, "staffmatch-search", true⟩
    ⟨actors, evaluations ++ searches ++ (if shard = 0 then batchRows else [])⟩
  let actorEdit (shard : Nat) (edit : LoadActorInterval → LoadActorInterval) :=
    base.modify (fun e => { e with actors := e.actors.modify edit 0 }) shard
  let rowEdit (index : Nat) (edit : LoadSourceRow → LoadSourceRow) :=
    base.modify (fun e => { e with rows := e.rows.modify edit index }) 0
  let cases := [
    base,
    base.map (fun e => { e with actors := e.actors.map (fun a => { a with ready_ms := 1500, ended_ms := 3000 }) }),
    actorEdit 4 (fun a => { a with ready_ms := 2001 }),
    actorEdit 4 (fun a => { a with ended_ms := 2294 }),
    actorEdit 0 (fun a => { a with ended_ms := a.ready_ms }),
    actorEdit 1 (fun a => { a with actor := 1 }),
    actorEdit 1 (fun a => { a with actor := 500 }),
    actorEdit 1 (fun a => { a with evaluation_started_ms := 1990 }),
    actorEdit 1 (fun a => { a with evaluation_elapsed_ms := 16 }),
    base.take 4,
    base.modify (fun e => { e with actors := e.actors.drop 1 }) 0,
    rowEdit 0 (fun r => { r with success := false }),
    rowEdit 100 (fun r => { r with success := false }),
    rowEdit 200 (fun r => { r with success := false }),
    rowEdit 201 (fun r => { r with started_ms := 2004 }),
    base.modify (fun e => { e with rows := e.rows.take 229 }) 0,
    (base.modify (fun e => { e with rows := e.rows.take 200 }) 0).modify
      (fun e => { e with rows := e.rows ++ batchRows }) 1]
  cases.map fun engines =>
    let engineJson := engines.map fun e =>
      let exports := loadSourceEngineJson ⟨e.rows, e.rows.filterMap fun r =>
        if r.success && r.label == "staffmatch-batch" then some ⟨r.started_ms, r.elapsed_ms, 10000⟩ else none⟩
      Json.mkObj [
        ("exports", exports),
        ("actors", toJson (e.actors.map fun a => Json.mkObj [
          ("actor", toJson a.actor), ("ready_ms", toJson a.ready_ms), ("ended_ms", toJson a.ended_ms),
          ("evaluation_started_ms", toJson a.evaluation_started_ms),
          ("evaluation_elapsed_ms", toJson a.evaluation_elapsed_ms)]))]
    Json.mkObj [("engines", toJson engineJson), ("allowed", toJson (loadOperatorWindowPasses engines))]

private def freshLoadVerdictCases : List Json :=
  let base : List LoadVerdictWitness := (List.range 500).map fun i =>
    ⟨i, i, i + 1, i + 1, i, i, false, "ACCEPT", "VERIFIED_REQUIREMENTS", some (1001 + i), 1001 + i⟩
  let edit (f : LoadVerdictWitness → LoadVerdictWitness) := base.modify f 0
  let cases : List (Bool × Nat × Nat × List LoadVerdictWitness) := [
    (true, 1000, 1500, base), (true, 999, 1501, base),
    (false, 1000, 1500, base), (true, 1501, 1500, base), (true, 0, 1500, base),
    (true, 1001, 1500, base), (true, 1000, 1499, base),
    (true, 1000, 1500, base.take 499),
    (true, 1000, 1500, edit fun w => { w with before_owner := 1, after_owner := 1 }),
    (true, 1000, 1500, edit fun w => { w with after_owner := 501 }),
    (true, 1000, 1500, edit fun w => { w with after_digest := 501 }),
    (true, 1000, 1500, edit fun w => { w with snapshot := 1, receipt_snapshot := 1 }),
    (true, 1000, 1500, edit fun w => { w with receipt_snapshot := 499 }),
    (true, 1000, 1500, edit fun w => { w with prior_exists := true }),
    (true, 1000, 1500, edit fun w => { w with verdict := "REJECT" }),
    (true, 1000, 1500, edit fun w => { w with reason := "SKILL_FIT" }),
    (true, 1000, 1500, edit fun w => { w with recorded_us := none }),
    (true, 1000, 1500, edit fun w => { w with receipt_us := 1002 })]
  cases.map fun (sameTarget, before, after, rows) => Json.mkObj [
    ("same_target", toJson sameTarget), ("before_us", toJson before), ("after_us", toJson after),
    ("rows", toJson (rows.map fun r => Json.mkObj [
      ("before_owner", toJson r.before_owner), ("after_owner", toJson r.after_owner),
      ("before_digest", toJson r.before_digest), ("after_digest", toJson r.after_digest),
      ("snapshot", toJson r.snapshot), ("receipt_snapshot", toJson r.receipt_snapshot),
      ("prior_exists", toJson r.prior_exists), ("verdict", toJson r.verdict), ("reason", toJson r.reason),
      ("recorded_us", toJson r.recorded_us), ("receipt_us", toJson r.receipt_us)])),
    ("allowed", toJson (freshLoadVerdictsPass sameTarget before after rows))]

private def loadEvaluationScopeCases : List Json :=
  let cases : List (Nat × Nat × Nat × Nat × Nat × Nat) := [
    (1000, 1001, 1000000, 1001000, 500, 500), (1000, 1001, 1000001, 1000999, 500, 500),
    (1000, 1001, 999999, 1001000, 500, 500), (1000, 1001, 1000000, 1001001, 500, 500),
    (1000, 1001, 1000000, 1000000, 500, 500), (1000, 1001, 1001000, 1000000, 500, 500),
    (1000, 1001, 1000000, 1001000, 500, 499), (1000, 1001, 1000000, 1001000, 500, 501)]
  cases.map fun (start, finish, before, after, count, reported) => Json.mkObj [
    ("start_ms", toJson start), ("end_ms", toJson finish), ("before_us", toJson before), ("after_us", toJson after),
    ("new_evaluations", toJson count), ("concurrent_operators", toJson reported),
    ("allowed", toJson (loadEvaluationScopeMatches start finish before after count reported))]

private def pitrCases : List Json :=
  let pass : PitrObservation := {
    restore_point_ms := 1000000, incident_ms := 1100000, resumed_ms := 2000000,
    expected_discrepancies := 2, quarantined_discrepancies := 2, unexpected_quarantines := 0
  }
  let cases := [pass] ++
    ([1099999, 1100000, 1100001].map fun n => { pass with restore_point_ms := n }) ++
    ([1099999, 1100000, 1100001].map fun n => { pass with resumed_ms := n }) ++
    ([299999, 300000, 300001].map fun n => { pass with restore_point_ms := pass.incident_ms - n }) ++
    ([1799999, 1800000, 1800001].map fun n => { pass with resumed_ms := pass.incident_ms + n }) ++ [
      { pass with expected_discrepancies := 0, quarantined_discrepancies := 0 },
      { pass with expected_discrepancies := 1, quarantined_discrepancies := 1 },
      { pass with quarantined_discrepancies := 1 },
      { pass with quarantined_discrepancies := 3 },
      { pass with unexpected_quarantines := 1 }]
  cases.map fun o => Json.mkObj [
    ("restore_point_ms", toJson o.restore_point_ms), ("incident_ms", toJson o.incident_ms),
    ("resumed_ms", toJson o.resumed_ms), ("expected_discrepancies", toJson o.expected_discrepancies),
    ("quarantined_discrepancies", toJson o.quarantined_discrepancies),
    ("unexpected_quarantines", toJson o.unexpected_quarantines), ("allowed", toJson (pitrPasses o))]

private def coverageCases : List Json :=
  let metrics : List (String × Nat) := [
    ("rust_lines", 90), ("rust_branches", 85), ("security_lines", 95), ("security_branches", 90),
    ("solver_lines", 92), ("solver_branches", 88), ("wasm_lines", 90),
    ("api_lines", 88), ("api_branches", 82), ("portal_lines", 85), ("portal_branches", 80),
    ("postgres_assertions", 100)]
  metrics.flatMap fun (metric, minimum) =>
    -- The fraction just half a percentage point below would pass if rounded up.
    let ratios := [(minimum, 100), (minimum - 1, 100), (0, 100),
      (0, 0), (101, 100), (2 * minimum - 1, 200)]
    ratios.map fun (covered, total) =>
      let o : CoverageRatio := ⟨covered, total, minimum⟩
      Json.mkObj [("metric", toJson metric), ("covered", toJson o.covered),
        ("total", toJson o.total), ("minimum_percent", toJson o.minimum_percent),
        ("allowed", toJson (coveragePasses o))]

private def stampCases : List Json :=
  let pass : StampObservation := {
    source_mode := "shared_rls", target_mode := "deployment_stamp",
    physical_isolation_verified := true, requests := 100, downtime_ms := 0, lost_transactions := 0,
    old_generation_writes := 2, fenced_writes := 2
  }
  let cases := [
    pass, { pass with requests := 1, old_generation_writes := 1, fenced_writes := 1 },
    { pass with source_mode := "deployment_stamp" }, { pass with target_mode := "shared_rls" },
    { pass with physical_isolation_verified := false }, { pass with requests := 0 },
    { pass with downtime_ms := 1 }, { pass with lost_transactions := 1 },
    { pass with old_generation_writes := 0, fenced_writes := 0 },
    { pass with fenced_writes := 1 }, { pass with fenced_writes := 3 }]
  cases.map fun o => Json.mkObj [
    ("source_mode", toJson o.source_mode), ("target_mode", toJson o.target_mode),
    ("physical_isolation_verified", toJson o.physical_isolation_verified),
    ("requests", toJson o.requests), ("downtime_ms", toJson o.downtime_ms),
    ("lost_transactions", toJson o.lost_transactions),
    ("old_generation_writes", toJson o.old_generation_writes), ("fenced_writes", toJson o.fenced_writes),
    ("allowed", toJson (stampPasses o))]

private def windowCases : List Json :=
  let pass : WindowObservation := ⟨1000000, 1000010, 1000020⟩
  let cases := [
    pass, ⟨0, 0, 0⟩,
    { pass with end_ms := pass.start_ms }, { pass with end_ms := pass.now_ms },
    { pass with start_ms := pass.end_ms + 1 }, { pass with end_ms := pass.now_ms + 1 },
    { pass with start_ms := pass.now_ms + 1, end_ms := pass.now_ms + 1 }] ++
    ([604799999, 604800000, 604800001].map fun age =>
      let now := pass.start_ms + age
      { pass with end_ms := now, now_ms := now })
  cases.map fun o => Json.mkObj [
    ("start_ms", toJson o.start_ms), ("end_ms", toJson o.end_ms), ("now_ms", toJson o.now_ms),
    ("allowed", toJson (windowPasses o))]

private def drillCases : List Json :=
  let windows : List (Nat × Nat × Nat × Nat) :=
    [(10, 10, 20, 20), (10, 11, 19, 20), (10, 9, 20, 20), (10, 10, 21, 20), (10, 19, 18, 20)]
  windows.map fun (startMs, incidentMs, resumedMs, endMs) => Json.mkObj [
    ("start_ms", toJson startMs), ("incident_ms", toJson incidentMs), ("resumed_ms", toJson resumedMs),
    ("end_ms", toJson endMs), ("allowed", toJson (drillInWindow startMs incidentMs resumedMs endMs))]

private def loadWorkloadCases : List Json :=
  let pass : LoadWorkloadObservation := {
    tool := "Azure Load Testing", staff := 100000, jobs := 20000, concurrent_operators := 500,
    batch_items := 10000, search_samples := 500, batch_samples := 30
  }
  let cases := [
    pass,
    { pass with
      staff := 100001, jobs := 20001, concurrent_operators := 501,
      batch_items := 10001, search_samples := 501, batch_samples := 31 },
    { pass with tool := "other" }, { pass with staff := 99999 }, { pass with jobs := 19999 },
    { pass with concurrent_operators := 499 }, { pass with batch_items := 9999 },
    { pass with search_samples := 499 }, { pass with batch_samples := 29 }]
  cases.map fun o => Json.mkObj [
    ("tool", toJson o.tool), ("staff", toJson o.staff), ("jobs", toJson o.jobs),
    ("concurrent_operators", toJson o.concurrent_operators), ("batch_items", toJson o.batch_items),
    ("search_samples", toJson o.search_samples), ("batch_samples", toJson o.batch_samples),
    ("allowed", toJson (loadWorkloadPasses o))]

private def pitrSystemsCases : List Json :=
  let pass := ["control_plane", "horizondb", "blob", "onelake"]
  let cases := [pass, pass.reverse, pass.drop 1, "unexpected" :: pass, "horizondb" :: pass.drop 1] ++
    pass.map (fun missing => pass.map (fun name => if name = missing then "unexpected" else name))
  cases.map fun systems => Json.mkObj [
    ("systems", toJson systems), ("allowed", toJson (pitrSystemsPasses systems))]

private def horizonDbCases : List Json :=
  let pass : HorizonDbObservation := {
    cluster_state := "Ready", pool_state := "Ready", parameters_sync_status := "InSync",
    preloaded_libraries := ["vector", "pg_search", "age", "postgis", "pg_durable", "azure_ai"],
    schemas := ["saas_control", "industry_master", "contract_finance", "matching_core", "pii_vault"],
    all_candidate_mcmf_verified := true, three_party_ledger_verified := true,
    production_smoke_verified := true, resource_hierarchy_verified := true,
    cluster_name := "synthetic-cluster", public_access := "Disabled", connection_status := "Approved",
    endpoint_state := "Succeeded", endpoint_group_ids := ["synthetic-cluster"],
    private_endpoint_links_verified := true, runtime_private_path_verified := true
  }
  let cases := [
    pass,
    { pass with
      preloaded_libraries := pass.preloaded_libraries.reverse, schemas := pass.schemas.reverse },
    { pass with cluster_state := "Provisioning" }, { pass with pool_state := "Updating" },
    { pass with parameters_sync_status := "OutOfSync" },
    { pass with preloaded_libraries := pass.preloaded_libraries.drop 1 },
    { pass with preloaded_libraries := "unexpected" :: pass.preloaded_libraries },
    { pass with preloaded_libraries := "pg_search" :: pass.preloaded_libraries.drop 1 },
    { pass with schemas := pass.schemas.drop 1 },
    { pass with schemas := "unexpected" :: pass.schemas },
    { pass with schemas := "industry_master" :: pass.schemas.drop 1 },
    { pass with all_candidate_mcmf_verified := false }, { pass with three_party_ledger_verified := false },
    { pass with production_smoke_verified := false }, { pass with resource_hierarchy_verified := false },
    { pass with public_access := "Enabled" }, { pass with connection_status := "Pending" },
    { pass with endpoint_state := "Failed" }, { pass with endpoint_group_ids := [] },
    { pass with endpoint_group_ids := ["synthetic-pool"] },
    { pass with endpoint_group_ids := ["synthetic-cluster", "synthetic-pool"] },
    { pass with private_endpoint_links_verified := false }, { pass with runtime_private_path_verified := false }]
  cases.map fun o => Json.mkObj [
    ("cluster_state", toJson o.cluster_state), ("pool_state", toJson o.pool_state),
    ("parameters_sync_status", toJson o.parameters_sync_status),
    ("preloaded_libraries", toJson o.preloaded_libraries), ("schemas", toJson o.schemas),
    ("all_candidate_mcmf_verified", toJson o.all_candidate_mcmf_verified),
    ("three_party_ledger_verified", toJson o.three_party_ledger_verified),
    ("production_smoke_verified", toJson o.production_smoke_verified),
    ("resource_hierarchy_verified", toJson o.resource_hierarchy_verified),
    ("private_endpoint_links_verified", toJson o.private_endpoint_links_verified),
    ("network", Json.mkObj [
      ("public_access", toJson o.public_access), ("connection_status", toJson o.connection_status),
      ("endpoint_state", toJson o.endpoint_state), ("endpoint_group_ids", toJson o.endpoint_group_ids),
      ("runtime_private_path_verified", toJson o.runtime_private_path_verified)]),
    ("allowed", toJson (horizonDbPasses o))]

private def horizonDbRuntimeProbeCases : List Json :=
  let expected := "10.1.2.3"
  let other := "10.1.2.4"
  let answers := [[], [expected], [expected, expected], [other], [expected, other],
    [other, expected], [expected, "2001:db8::1"]]
  answers.flatMap fun resolved => [true, false].map fun connected => Json.mkObj [
    ("expected", toJson expected), ("resolved", toJson resolved), ("connected", toJson connected),
    ("allowed", toJson (horizonDbRuntimeProbePasses expected resolved connected))]

private def wasmCases : List Json :=
  let pass : WasmObservation := ⟨1000000, 0, 0, 0⟩
  let cases := [
    pass, { pass with iterations := 1000001 }, { pass with iterations := 999999 },
    { pass with crashes := 1 }, { pass with leaks := 1 }, { pass with over_budget_calls := 1 }]
  cases.map fun o => Json.mkObj [
    ("iterations", toJson o.iterations), ("crashes", toJson o.crashes),
    ("leaks", toJson o.leaks), ("over_budget_calls", toJson o.over_budget_calls),
    ("allowed", toJson (wasmPasses o))]

private def wasmFuzzCases : List Json :=
  let pass : WasmFuzzObservation := ⟨1000000, 1000000, 1000000, 0, true, false⟩
  let cases := [
    pass, { pass with iterations := 1000001, progress_iterations := 1000001, final_iterations := 1000001 },
    { pass with iterations := 999999, progress_iterations := 999999, final_iterations := 999999 },
    { pass with progress_iterations := 999999 }, { pass with final_iterations := 1000001 },
    { pass with exit_code := 1 }, { pass with complete_log := false },
    { pass with diagnostic_seen := true }]
  cases.map fun o => Json.mkObj [
    ("iterations", toJson o.iterations), ("progress_iterations", toJson o.progress_iterations),
    ("final_iterations", toJson o.final_iterations), ("exit_code", toJson o.exit_code),
    ("complete_log", toJson o.complete_log), ("diagnostic_seen", toJson o.diagnostic_seen),
    ("allowed", toJson (wasmFuzzPasses o))]

private def wasmTimingCases : List Json :=
  let pass : WasmTimingObservation := {
    samples_count := 10000, observed_max_ns := 5000000, reported_max_ns := 5000000,
    observed_over_5ms := 0, reported_over_5ms := 0, deadline_exceeded_including_warmup := 0
  }
  let overBudget := { pass with
    observed_max_ns := 5000001, reported_max_ns := 5000001,
    observed_over_5ms := 1, reported_over_5ms := 1 }
  let cases := [
    pass, { pass with samples_count := 9999 }, { pass with samples_count := 10001 },
    { pass with samples_count := 1000000 }, { pass with samples_count := 1000001 },
    { pass with samples_count := 0, observed_max_ns := 0, reported_max_ns := 0 },
    { pass with observed_max_ns := 4999999, reported_max_ns := 4999999 },
    overBudget, { pass with reported_max_ns := 4999999 }, { pass with reported_over_5ms := 1 },
    { pass with deadline_exceeded_including_warmup := 1 },
    { overBudget with reported_max_ns := 5000000, reported_over_5ms := 0 }]
  cases.map fun o => Json.mkObj [
    ("samples_count", toJson o.samples_count), ("observed_max_ns", toJson o.observed_max_ns),
    ("reported_max_ns", toJson o.reported_max_ns), ("observed_over_5ms", toJson o.observed_over_5ms),
    ("reported_over_5ms", toJson o.reported_over_5ms),
    ("deadline_exceeded_including_warmup", toJson o.deadline_exceeded_including_warmup),
    ("allowed", toJson (wasmTimingPasses o))]

private def countsJson (counts : CheckCounts) : Json :=
  Json.mkObj [("passed", toJson counts.passed), ("total", toJson counts.total)]

private def fabricCases : List Json :=
  let pass : FabricObservation := {
    partitions_total := 2, partitions_scanned := 2, pii_findings := 0,
    small_cohort_checks := ⟨1, 1⟩, isolation_checks := ⟨2, 2⟩, live_causal_checks := ⟨3, 3⟩
  }
  let failures (total : Nat) : List CheckCounts := [⟨0, 0⟩, ⟨total - 1, total⟩, ⟨total + 1, total⟩]
  let cases := [
    pass, { pass with partitions_total := 1, partitions_scanned := 1 },
    { pass with partitions_total := 0, partitions_scanned := 0 },
    { pass with partitions_scanned := 1 }, { pass with partitions_scanned := 3 },
    { pass with pii_findings := 1 }] ++
    ((failures pass.small_cohort_checks.total).map fun c => { pass with small_cohort_checks := c }) ++
    ((failures pass.isolation_checks.total).map fun c => { pass with isolation_checks := c }) ++
    ((failures pass.live_causal_checks.total).map fun c => { pass with live_causal_checks := c })
  cases.map fun o => Json.mkObj [
    ("partitions_total", toJson o.partitions_total), ("partitions_scanned", toJson o.partitions_scanned),
    ("pii_findings", toJson o.pii_findings), ("small_cohort_checks", countsJson o.small_cohort_checks),
    ("isolation_checks", countsJson o.isolation_checks), ("live_causal_checks", countsJson o.live_causal_checks),
    ("allowed", toJson (fabricPasses o))]

private def fabricScanCases : List Json :=
  let commit := String.mk (List.replicate 40 'a')
  let otherCommit := String.mk (List.replicate 40 'b')
  let cases : List (String × Nat × Nat × Nat) :=
    [(commit, 3, 3, 3), (otherCommit, 3, 3, 3), (commit, 0, 0, 0), (commit, 2, 2, 3),
      (commit, 3, 2, 3), (commit, 2, 3, 3)]
  cases.map fun (scanCommit, total, scanned, observed) => Json.mkObj [
    ("commit", toJson commit), ("scan_commit", toJson scanCommit), ("partitions_total", toJson total),
    ("partitions_scanned", toJson scanned), ("observed_partitions", toJson observed),
    ("allowed", toJson (fabricScanMatches commit scanCommit total scanned observed))]

private def fabricCohortCountCases : List Json :=
  let cases : List (CheckCounts × CheckCounts × Nat × Nat) :=
    [(⟨3, 3⟩, ⟨6, 6⟩, 3, 6), (⟨0, 0⟩, ⟨6, 6⟩, 0, 6), (⟨3, 3⟩, ⟨0, 0⟩, 3, 0),
     (⟨2, 2⟩, ⟨6, 6⟩, 3, 6), (⟨3, 3⟩, ⟨5, 5⟩, 3, 6), (⟨3, 4⟩, ⟨6, 6⟩, 3, 6),
     (⟨3, 3⟩, ⟨5, 6⟩, 3, 6), (⟨3, 3⟩, ⟨6, 7⟩, 3, 6), (⟨2, 3⟩, ⟨6, 6⟩, 3, 6)]
  cases.map fun (small, isolation, observedSmall, observedIsolation) => Json.mkObj [
    ("small_cohort_checks", countsJson small), ("isolation_checks", countsJson isolation),
    ("observed_small_cohort", toJson observedSmall), ("observed_isolation", toJson observedIsolation),
    ("allowed", toJson (fabricCohortsMatch small isolation observedSmall observedIsolation))]

private def fabricCausalCountCases : List Json :=
  let cases : List (CheckCounts × Nat) := [(⟨3, 3⟩, 3), (⟨0, 0⟩, 0), (⟨2, 2⟩, 3), (⟨2, 3⟩, 3), (⟨3, 4⟩, 3)]
  cases.map fun (checks, observed) => Json.mkObj [
    ("live_causal_checks", countsJson checks), ("observed_causal", toJson observed),
    ("allowed", toJson (fabricCausalMatches checks observed))]

def json : Json :=
  Json.mkObj [("admission", toJson admissionCases), ("load", toJson loadCases),
    ("load_source", toJson loadSourceCases),
    ("load_actor_fixture", toJson loadActorFixtureCases), ("load_operator_window", toJson loadWindowCases),
    ("load_fresh_verdicts", toJson freshLoadVerdictCases), ("load_evaluation_scope", toJson loadEvaluationScopeCases),
    ("pitr", toJson pitrCases), ("coverage", toJson coverageCases), ("stamp", toJson stampCases),
    ("window", toJson windowCases), ("load_workload", toJson loadWorkloadCases),
    ("pitr_systems", toJson pitrSystemsCases), ("horizondb", toJson horizonDbCases),
    ("horizondb_runtime_probe", toJson horizonDbRuntimeProbeCases),
    ("wasm", toJson wasmCases), ("wasm_fuzz", toJson wasmFuzzCases), ("wasm_timing", toJson wasmTimingCases),
    ("fabric", toJson fabricCases), ("fabric_scan", toJson fabricScanCases),
    ("fabric_cohort_counts", toJson fabricCohortCountCases), ("fabric_causal_counts", toJson fabricCausalCountCases),
    ("pitr_window", toJson drillCases),
    ("solver_benchmark", SolverBenchmarkPolicyOracle.json), ("mutations", MutationGateOracle.json),
    ("hosted_lean", toJson hostedLeanCases), ("release", toJson releaseCases)]

def main : IO Unit :=
  IO.println json.compress

end ReleaseAdmissionOracle
