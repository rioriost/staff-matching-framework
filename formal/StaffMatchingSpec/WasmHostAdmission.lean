import Std

namespace StaffMatchingSpec

inductive WasmHostFailure where
  | engine | epochClock | artifactSize | digestMismatch | invalidComponent | importsForbidden
  | invalidInputScore | inputLimit | execution | deadlineExceeded
  | guestRejected | invalidAdjustment | outputLimit
  deriving DecidableEq

structure WasmResourcePolicy where
  memories : Nat
  memoryBytes : Nat
  instances : Nat
  tables : Nat
  tableElements : Nat
  trapOnGrowFailure : Bool
  wasmStackBytes : Nat
  memory64 : Bool
  multiMemory : Bool
  fuelPerCall : Nat
  timeBudgetMs : Nat
  epochTickMs : Nat

def wasmResourcePolicy : WasmResourcePolicy :=
  ⟨1, 16 * 1024 * 1024, 16, 4, 1024, true, 256 * 1024, false, false, 500000, 5, 1⟩

/-- Configuration passed to Wasmtime, not a proof of engine enforcement or scheduling. -/
theorem wasm_host_resource_configuration :
    wasmResourcePolicy.memories = 1 ∧ wasmResourcePolicy.memoryBytes = 16777216 ∧
    wasmResourcePolicy.instances = 16 ∧ wasmResourcePolicy.tables = 4 ∧
    wasmResourcePolicy.tableElements = 1024 ∧ wasmResourcePolicy.trapOnGrowFailure = true ∧
    wasmResourcePolicy.wasmStackBytes = 262144 ∧
    wasmResourcePolicy.memory64 = false ∧ wasmResourcePolicy.multiMemory = false ∧
    wasmResourcePolicy.fuelPerCall = 500000 ∧ wasmResourcePolicy.timeBudgetMs = 5 ∧
    wasmResourcePolicy.epochTickMs = 1 := by decide

/-- Policy passed to the limiter: growth must satisfy both the configured per-resource cap
    and any engine-provided maximum. Even permitted growth may fail to allocate. -/
def wasmStoreGrowth (linearMemory : Bool) (desired : Nat) (maximum : Option Nat) :
    Except WasmHostFailure Unit :=
  let cap := if linearMemory then wasmResourcePolicy.memoryBytes else wasmResourcePolicy.tableElements
  if desired ≤ cap && maximum.all (fun limit => desired ≤ limit) then .ok ()
  else .error .execution

theorem wasm_store_growth_respects_both_caps (linearMemory : Bool) (desired : Nat)
    (maximum : Option Nat) :
    wasmStoreGrowth linearMemory desired maximum = .ok () ↔
      desired ≤ (if linearMemory then 16777216 else 1024) ∧
      (∀ limit, maximum = some limit → desired ≤ limit) := by
  cases linearMemory <;> cases maximum <;> simp [wasmStoreGrowth, wasmResourcePolicy] <;>
    split <;> simp_all [and_comm]

/-- Inputs to this policy are observed initialization results, not predictions about the OS. -/
def wasmHostStartup (engineReady clockReady : Bool) : Except WasmHostFailure Unit :=
  if !engineReady then .error .engine
  else if !clockReady then .error .epochClock
  else .ok ()

theorem wasm_host_startup_requires_engine_and_clock (engineReady clockReady : Bool) :
    (wasmHostStartup engineReady clockReady = .ok () ↔ engineReady = true ∧ clockReady = true) ∧
    (wasmHostStartup engineReady clockReady = .error .engine ↔ engineReady = false) ∧
    (wasmHostStartup engineReady clockReady = .error .epochClock ↔
      engineReady = true ∧ clockReady = false) := by
  cases engineReady <;> cases clockReady <;> simp [wasmHostStartup]

structure WasmArtifactObservation where
  bytes : Nat
  digestMatches : Bool
  compiled : Bool
  hasImports : Bool
  hooksBound : Bool

private def artifactSizeFits (bytes : Nat) : Prop :=
  1 ≤ bytes ∧ bytes ≤ 1048576

private instance (bytes : Nat) : Decidable (artifactSizeFits bytes) :=
  inferInstanceAs (Decidable (1 ≤ bytes ∧ bytes ≤ 1048576))

/-- Inspector results concern the actual binary and typed WIT binding; no cryptographic,
    Wasm parser, linker, or binding soundness claim is made here. -/
def wasmArtifactAdmission (a : WasmArtifactObservation) : Except WasmHostFailure Unit :=
  if ¬artifactSizeFits a.bytes then .error .artifactSize
  else if !a.digestMatches then .error .digestMismatch
  else if !a.compiled then .error .invalidComponent
  else if a.hasImports then .error .importsForbidden
  else if !a.hooksBound then .error .invalidComponent
  else .ok ()

theorem wasm_artifact_admission_iff (a : WasmArtifactObservation) :
    wasmArtifactAdmission a = .ok () ↔
      1 ≤ a.bytes ∧ a.bytes ≤ 1048576 ∧ a.digestMatches = true ∧ a.compiled = true ∧
      a.hasImports = false ∧ a.hooksBound = true := by
  rcases a with ⟨bytes, digest, compiled, imports, hooks⟩
  by_cases size : artifactSizeFits bytes <;> cases digest <;> cases compiled <;>
    cases imports <;> cases hooks <;>
    simp [wasmArtifactAdmission, size] <;> unfold artifactSizeFits at size <;> omega

theorem wasm_artifact_first_failure (a : WasmArtifactObservation) :
    (wasmArtifactAdmission a = .error .artifactSize ↔ a.bytes = 0 ∨ 1048576 < a.bytes) ∧
    (wasmArtifactAdmission a = .error .digestMismatch ↔
      1 ≤ a.bytes ∧ a.bytes ≤ 1048576 ∧ a.digestMatches = false) ∧
    (wasmArtifactAdmission a = .error .invalidComponent ↔
      1 ≤ a.bytes ∧ a.bytes ≤ 1048576 ∧ a.digestMatches = true ∧
      (a.compiled = false ∨ a.hasImports = false ∧ a.hooksBound = false)) ∧
    (wasmArtifactAdmission a = .error .importsForbidden ↔
      1 ≤ a.bytes ∧ a.bytes ≤ 1048576 ∧ a.digestMatches = true ∧
      a.compiled = true ∧ a.hasImports = true) := by
  rcases a with ⟨bytes, digest, compiled, imports, hooks⟩
  have sizeError : ¬artifactSizeFits bytes ↔ bytes = 0 ∨ 1048576 < bytes := by
    unfold artifactSizeFits
    omega
  by_cases size : artifactSizeFits bytes <;> cases digest <;> cases compiled <;>
    cases imports <;> cases hooks <;>
    simp [wasmArtifactAdmission, size, ← sizeError] <;>
    unfold artifactSizeFits at size <;> omega

-- A binary64 payload is the unsigned integer represented by the 64 bits (Rust f64::to_bits).
-- Its sign and magnitude encode the exact rounding of the Rust literals, not decimal reals.
private def signBit : Nat := 0x8000000000000000
private def infinityBits : Nat := 0x7ff0000000000000
private def oneBits : Nat := 0x3ff0000000000000
private def capBits : Nat := 0x3fc3333333333333

def wasmUnitScore (bits : Nat) : Bool :=
  decide (bits ≤ oneBits ∨ bits = signBit)

theorem wasm_unit_score_nonnegative_at_most_one_or_negative_zero (bits : Nat) :
    wasmUnitScore bits = true ↔ bits ≤ 0x3ff0000000000000 ∨ bits = 0x8000000000000000 := by
  simp [wasmUnitScore, oneBits, signBit]

structure WasmHookInput where
  skillScoreBits : Nat
  shiftPreferenceBits : Nat
  staffId : String
  jobId : String
  categoryCode : String
  certifications : List String
  requiredCertifications : List String

private def certsFit (values : List String) : Bool :=
  decide (values.length ≤ 32) && values.all (fun text => text.utf8ByteSize ≤ 128)

private def inputTextFits (i : WasmHookInput) : Bool :=
  [i.staffId, i.jobId, i.categoryCode].all (fun text => text.utf8ByteSize ≤ 128) &&
    certsFit i.certifications && certsFit i.requiredCertifications

def wasmInputAdmission (i : WasmHookInput) : Except WasmHostFailure Unit :=
  if !(wasmUnitScore i.skillScoreBits && wasmUnitScore i.shiftPreferenceBits) then
    .error .invalidInputScore
  else if !inputTextFits i then .error .inputLimit
  else .ok ()

theorem wasm_input_admission_iff (i : WasmHookInput) :
    wasmInputAdmission i = .ok () ↔
      wasmUnitScore i.skillScoreBits = true ∧ wasmUnitScore i.shiftPreferenceBits = true ∧
      i.staffId.utf8ByteSize ≤ 128 ∧ i.jobId.utf8ByteSize ≤ 128 ∧
      i.categoryCode.utf8ByteSize ≤ 128 ∧
      i.certifications.length ≤ 32 ∧ (∀ c ∈ i.certifications, c.utf8ByteSize ≤ 128) ∧
      i.requiredCertifications.length ≤ 32 ∧
      (∀ c ∈ i.requiredCertifications, c.utf8ByteSize ≤ 128) := by
  have textFits : inputTextFits i = true ↔
      i.staffId.utf8ByteSize ≤ 128 ∧ i.jobId.utf8ByteSize ≤ 128 ∧
      i.categoryCode.utf8ByteSize ≤ 128 ∧
      i.certifications.length ≤ 32 ∧ (∀ c ∈ i.certifications, c.utf8ByteSize ≤ 128) ∧
      i.requiredCertifications.length ≤ 32 ∧
      (∀ c ∈ i.requiredCertifications, c.utf8ByteSize ≤ 128) := by
    simp [inputTextFits, certsFit, List.all_eq_true, Bool.and_eq_true, and_assoc]
  rw [← textFits]
  cases skill : wasmUnitScore i.skillScoreBits <;>
    cases shift : wasmUnitScore i.shiftPreferenceBits <;>
    cases text : inputTextFits i <;> simp [wasmInputAdmission, skill, shift, text]

theorem wasm_invalid_scores_take_priority (i : WasmHookInput) :
    wasmInputAdmission i = .error .invalidInputScore ↔
      wasmUnitScore i.skillScoreBits = false ∨ wasmUnitScore i.shiftPreferenceBits = false := by
  cases skill : wasmUnitScore i.skillScoreBits <;>
    cases shift : wasmUnitScore i.shiftPreferenceBits <;>
    cases text : inputTextFits i <;> simp [wasmInputAdmission, skill, shift, text]

private def magnitude (bits : Nat) : Nat := bits % signBit

def wasmClampDeltaBits (bits : Nat) : Nat :=
  if magnitude bits ≤ capBits then bits
  else if bits < signBit then capBits else signBit + capBits

theorem wasm_clamp_delta_bits_exact (bits : Nat) :
    wasmClampDeltaBits bits % 0x8000000000000000 =
      min (bits % 0x8000000000000000) 0x3fc3333333333333 ∧
    (wasmClampDeltaBits bits < 0x8000000000000000 ↔ bits < 0x8000000000000000) ∧
    (bits % 0x8000000000000000 ≤ 0x3fc3333333333333 → wasmClampDeltaBits bits = bits) := by
  unfold wasmClampDeltaBits
  split
  · simp_all [magnitude, capBits, signBit, Nat.min_eq_left]
  · rename_i above
    have above' : 0x3fc3333333333333 < bits % 0x8000000000000000 :=
      Nat.lt_of_not_ge above
    split <;> simp_all [capBits, signBit, Nat.min_eq_right (Nat.le_of_lt above')] <;> omega

structure WasmLiftedScore where
  deltaBits : Nat
  reasonCode : String
  explanation : String

/-- The WIT `err(string)` payload is discarded. For WIT `ok`, validate before clamping. -/
def wasmScoreOutput (result : Except String WasmLiftedScore) :
    Except WasmHostFailure WasmLiftedScore :=
  match result with
  | .error _ => .error .guestRejected
  | .ok score =>
    if infinityBits ≤ magnitude score.deltaBits then .error .invalidAdjustment
    else if 512 < score.reasonCode.utf8ByteSize ∨ 512 < score.explanation.utf8ByteSize then
      .error .outputLimit
    else .ok { score with deltaBits := wasmClampDeltaBits score.deltaBits }

theorem wasm_score_success_iff (score checked : WasmLiftedScore) :
    wasmScoreOutput (.ok score) = .ok checked ↔
      score.deltaBits % 0x8000000000000000 < 0x7ff0000000000000 ∧
      score.reasonCode.utf8ByteSize ≤ 512 ∧ score.explanation.utf8ByteSize ≤ 512 ∧
      checked = { score with deltaBits := wasmClampDeltaBits score.deltaBits } := by
  by_cases finite : infinityBits ≤ magnitude score.deltaBits <;>
    by_cases text : 512 < score.reasonCode.utf8ByteSize ∨ 512 < score.explanation.utf8ByteSize <;>
    simp [wasmScoreOutput, finite, text, eq_comm] <;>
    simp_all [infinityBits, magnitude, signBit] <;>
    omega

theorem wasm_score_success_is_bounded (result : Except String WasmLiftedScore)
    (checked : WasmLiftedScore) (success : wasmScoreOutput result = .ok checked) :
    checked.deltaBits % 0x8000000000000000 ≤ 0x3fc3333333333333 ∧
      checked.reasonCode.utf8ByteSize ≤ 512 ∧ checked.explanation.utf8ByteSize ≤ 512 := by
  cases result with
  | error message => simp [wasmScoreOutput] at success
  | ok score =>
    obtain ⟨_, reason, explanation, rfl⟩ := (wasm_score_success_iff score checked).mp success
    have bound := (wasm_clamp_delta_bits_exact score.deltaBits).1
    exact ⟨bound ▸ Nat.min_le_right _ _, reason, explanation⟩

theorem wasm_score_guest_error_and_nonfinite_priority (message : String) (score : WasmLiftedScore) :
    wasmScoreOutput (.error message) = .error .guestRejected ∧
    (wasmScoreOutput (.ok score) = .error .invalidAdjustment ↔
      0x7ff0000000000000 ≤ score.deltaBits % 0x8000000000000000) := by
  by_cases finite : infinityBits ≤ magnitude score.deltaBits <;>
    by_cases text : 512 < score.reasonCode.utf8ByteSize ∨ 512 < score.explanation.utf8ByteSize <;>
    simp [wasmScoreOutput, finite, text] <;> simp_all [infinityBits, magnitude, signBit]

structure WasmLiftedViolation where
  ruleCode : String
  severity : String
  message : String

private def violationsFit (violations : List WasmLiftedViolation) : Bool :=
  decide (violations.length ≤ 32) && violations.all (fun v =>
      v.ruleCode.utf8ByteSize ≤ 512 && v.severity.utf8ByteSize ≤ 512 &&
      v.message.utf8ByteSize ≤ 512)

def wasmComplianceOutput (violations : List WasmLiftedViolation) :
    Except WasmHostFailure (List WasmLiftedViolation) :=
  if violationsFit violations then .ok violations
  else .error .outputLimit

theorem wasm_compliance_success_iff (violations accepted : List WasmLiftedViolation) :
    wasmComplianceOutput violations = .ok accepted ↔
      accepted = violations ∧ violations.length ≤ 32 ∧
      (∀ v ∈ violations, v.ruleCode.utf8ByteSize ≤ 512 ∧ v.severity.utf8ByteSize ≤ 512 ∧
                        v.message.utf8ByteSize ≤ 512) := by
  have fits : violationsFit violations = true ↔
      violations.length ≤ 32 ∧
      (∀ v ∈ violations, v.ruleCode.utf8ByteSize ≤ 512 ∧ v.severity.utf8ByteSize ≤ 512 ∧
                        v.message.utf8ByteSize ≤ 512) := by
    simp [violationsFit, Bool.and_eq_true, List.all_eq_true, and_assoc]
  rw [← fits]
  cases h : violationsFit violations <;> simp [wasmComplianceOutput, h, eq_comm]

/-- For an engine error at instantiate/invoke, only the observed interrupt trap maps to timeout.
    Installing fuel, which does not run the guest, instead uses the ordinary execution error. -/
def wasmExecutionFailure (guestInterrupt : Bool) : WasmHostFailure :=
  if guestInterrupt then .deadlineExceeded else .execution

theorem wasm_only_interrupt_is_deadline_execution_failure (guestInterrupt : Bool) :
    (wasmExecutionFailure guestInterrupt = .deadlineExceeded ↔ guestInterrupt = true) ∧
    (wasmExecutionFailure guestInterrupt = .execution ↔ guestInterrupt = false) := by
  cases guestInterrupt <;> decide

/-- Project decision upon a clock observation, not a claim about when the epoch callback runs. -/
def wasmDeadlineReached (now deadline : Nat) : Bool :=
  decide (deadline ≤ now)

theorem wasm_epoch_interrupt_requires_store_deadline (now deadline : Nat) :
    (wasmDeadlineReached now deadline = true ↔ deadline ≤ now) ∧
    (wasmDeadlineReached now deadline = false ↔ now < deadline) := by
  simp [wasmDeadlineReached, Nat.not_le]

/-- The post-call host guard rejects a success observed at or after its deadline; it preserves
    failures. This is not a theorem that a guest or host call stops by the deadline. -/
def wasmFinishCall (result : Except WasmHostFailure α) (now deadline : Nat) :
    Except WasmHostFailure α :=
  match result with
  | .error error => .error error
  | .ok value => if wasmDeadlineReached now deadline then .error .deadlineExceeded else .ok value

theorem wasm_late_success_is_discarded_but_errors_preserved (result : Except WasmHostFailure α)
    (now deadline : Nat) (value : α) (error : WasmHostFailure) :
    (wasmFinishCall result now deadline = .ok value ↔ result = .ok value ∧ now < deadline) ∧
    wasmFinishCall (.error error : Except WasmHostFailure α) now deadline = .error error := by
  cases result with
  | error error => simp [wasmFinishCall]
  | ok got => simp [wasmFinishCall, wasmDeadlineReached]; split <;> simp_all [Nat.not_le]

end StaffMatchingSpec
