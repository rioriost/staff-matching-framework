import Lean
import StaffMatchingSpec.WasmHostAdmission

namespace WasmAdmissionOracle

open Lean StaffMatchingSpec

private def failureName : WasmHostFailure → String
  | .engine => "engine"
  | .epochClock => "epoch_clock"
  | .artifactSize => "artifact_size"
  | .digestMismatch => "digest_mismatch"
  | .invalidComponent => "invalid_component"
  | .importsForbidden => "imports_forbidden"
  | .invalidInputScore => "invalid_input_score"
  | .inputLimit => "input_limit"
  | .execution => "execution"
  | .deadlineExceeded => "deadline_exceeded"
  | .guestRejected => "guest_rejected"
  | .invalidAdjustment => "invalid_adjustment"
  | .outputLimit => "output_limit"

private def decision : Except WasmHostFailure α → Json
  | .ok _ => toJson "ok"
  | .error failure => toJson (failureName failure)

private def artifactCases : List Json := Id.run do
  let mut rows := []
  -- Small artifacts are representatives of the in-range size class; Rust supplies real
  -- compiled fixtures instead of injecting compiler, import or typed-binding outcomes.
  let artifacts : List (String × Nat × Bool × Bool × Bool) := [
    ("fixture", 1, true, false, true), ("with_import", 1, true, true, true),
    ("import_without_hooks", 1, true, true, false),
    ("without_scoring", 1, true, false, false), ("without_compliance", 1, true, false, false),
    ("ordinary_data", 0, false, false, false), ("ordinary_data", 1, false, false, false),
    ("ordinary_data", 1048576, false, false, false), ("ordinary_data", 1048577, false, false, false)]
  for (artifact, size, compiled, imports, hooks) in artifacts do
    for pinned in [true, false] do
      rows := Json.mkObj [
        ("artifact", toJson artifact), ("size", toJson size), ("pinned", toJson pinned),
        ("expected", decision (wasmArtifactAdmission ⟨size, pinned, compiled, imports, hooks⟩))] :: rows
  return rows.reverse

private def utf8 (bytes : Nat) : String :=
  String.mk (List.replicate (bytes / 2) 'é' ++ List.replicate (bytes % 2) 'x')

private def inputCases : List Json := Id.run do
  let base : WasmHookInput := ⟨0x3fe8000000000000, 0x3fe0000000000000, "staff", "job", "category",
    ["cert"], ["required"]⟩
  let scoreBits : List Nat := [
    0, 1, 0x8000000000000000, 0x8000000000000001, 0x3fefffffffffffff, 0x3ff0000000000000,
    0x3ff0000000000001, 0x7ff0000000000000, 0xfff0000000000000, 0x7ff8000000000000,
    0xfff8000000000000]
  let mut inputs := [base, ⟨0, 0, "", "", "", [], []⟩]
  for bits in scoreBits do
    inputs := inputs ++ [{ base with skillScoreBits := bits }, { base with shiftPreferenceBits := bits }]
  for bytes in [127, 128, 129] do
    let text := utf8 bytes
    inputs := inputs ++ [{ base with staffId := text }, { base with jobId := text },
      { base with categoryCode := text }, { base with certifications := ["cert", text] },
      { base with requiredCertifications := ["required", text] }]
  for count in [31, 32, 33] do
    let certs := List.replicate count (utf8 128)
    inputs := inputs ++ [{ base with certifications := certs }, { base with requiredCertifications := certs }]
  inputs := inputs ++ [
    { base with skillScoreBits := 0x7ff0000000000000, staffId := utf8 129 },
    { base with shiftPreferenceBits := 0x8000000000000001, requiredCertifications := List.replicate 33 "" }]
  return inputs.map fun input => Json.mkObj [
    ("skill_score_bits", toJson input.skillScoreBits),
    ("shift_preference_bits", toJson input.shiftPreferenceBits),
    ("staff_id", toJson input.staffId), ("job_id", toJson input.jobId),
    ("category_code", toJson input.categoryCode), ("certifications", toJson input.certifications),
    ("required_certifications", toJson input.requiredCertifications),
    ("expected", decision (wasmInputAdmission input))]

private def scoreCases : List Json := Id.run do
  let base : WasmLiftedScore := ⟨0x3fc3333333333333, "fixture", "reason"⟩
  let mut inputs : List (Except String WasmLiftedScore) := [.error "guest message", .error (utf8 513)]
  for sign in [0, 0x8000000000000000] do
    for mag in [0, 1, 0x3fc3333333333332, 0x3fc3333333333333, 0x3fc3333333333334,
        0x7fefffffffffffff, 0x7ff0000000000000, 0x7ff8000000000000] do
      inputs := inputs ++ [.ok { base with deltaBits := sign + mag }]
  for bytes in [0, 511, 512, 513] do
    inputs := inputs ++ [.ok { base with reasonCode := utf8 bytes }, .ok { base with explanation := utf8 bytes }]
  inputs := inputs ++ [.ok ⟨0x7ff8000000000000, utf8 513, utf8 513⟩]
  return inputs.map fun input =>
    let checked := wasmScoreOutput input
    let fields := match input with
      | .error text => [("guest_error", toJson text)]
      | .ok score => [("delta_bits", toJson score.deltaBits),
          ("reason_code", toJson score.reasonCode), ("explanation", toJson score.explanation)]
    Json.mkObj (fields ++ [("expected", decision checked), ("expected_delta_bits", toJson
      (match checked with | .ok score => some score.deltaBits | .error _ => none))])

private def complianceCases : List Json := Id.run do
  let base : WasmLiftedViolation := ⟨"license", "warning", "check license"⟩
  let mut inputs := [[], [base]]
  for count in [31, 32, 33] do
    inputs := inputs ++ [List.replicate count base]
  for bytes in [511, 512, 513] do
    let text := utf8 bytes
    inputs := inputs ++ [[base, { base with ruleCode := text }],
      [base, { base with severity := text }], [base, { base with message := text }]]
  return inputs.map fun input => Json.mkObj [
    ("violations", toJson (input.map (fun violation =>
      [violation.ruleCode, violation.severity, violation.message]))),
    ("expected", decision (wasmComplianceOutput input))]

private def growthCases : List Json := Id.run do
  let mut rows := []
  for (memory, cap, step) in [(true, wasmResourcePolicy.memoryBytes, 65536),
      (false, wasmResourcePolicy.tableElements, 1)] do
    for desired in [cap - step, cap, cap + step] do
      for maximum in [none, some (cap - step), some (cap + step)] do
        rows := Json.mkObj [("memory", toJson memory), ("desired", toJson desired),
          ("maximum", toJson maximum), ("expected", decision (wasmStoreGrowth memory desired maximum))] :: rows
  return rows.reverse

private def finishCases : List Json := Id.run do
  let mut rows := []
  for now in [99, 100, 101] do
    for ok in [true, false] do
      let result := if ok then .ok () else .error .guestRejected
      rows := Json.mkObj [("now", toJson now), ("deadline", toJson (100 : Nat)),
        ("epoch_interrupt", toJson (wasmDeadlineReached now 100)),
        ("success", toJson ok), ("expected", decision (wasmFinishCall result now 100))] :: rows
  return rows.reverse

def json : Json :=
  let limits := wasmResourcePolicy
  let groups := [("artifacts", artifactCases), ("inputs", inputCases), ("scores", scoreCases),
    ("compliance", complianceCases), ("growth", growthCases), ("finish", finishCases)]
  Json.mkObj ([
    ("schema_version", toJson (1 : Nat)), ("case_count", toJson ((groups.map (·.2.length)).sum)),
    ("resources", Json.mkObj [
      ("memories", toJson limits.memories), ("instances", toJson limits.instances),
      ("tables", toJson limits.tables), ("fuel_per_call", toJson limits.fuelPerCall),
      ("stack_bytes", toJson limits.wasmStackBytes), ("memory64", toJson limits.memory64),
      ("multi_memory", toJson limits.multiMemory), ("time_budget_ms", toJson limits.timeBudgetMs),
      ("epoch_tick_ms", toJson limits.epochTickMs), ("trap_on_grow_failure", toJson limits.trapOnGrowFailure)])]
    ++ groups.map (fun (name, cases) => (name, toJson cases)))

end WasmAdmissionOracle
