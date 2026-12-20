namespace StaffMatchingSpec

structure DemoCandidateInput where
  sameTenant : Bool
  laborCompliant : Bool
  status : String
  slots : Nat
  minimumWage : Option Nat
  offeredWage : Int
  regulatedOccupation : Bool
  required : List String
  held : List String

private def containsQualification (needle : List Char) : List Char → Bool
  | [] => needle.isEmpty
  | head :: tail => needle.isPrefixOf (head :: tail) || containsQualification needle tail

def demoCandidateEligible (input : DemoCandidateInput) : Bool :=
  input.sameTenant && input.laborCompliant &&
    decide (input.status = "open" ∨ input.status = "") && decide (input.slots > 0) &&
    (match input.minimumWage with
      | none => false
      | some minimum => decide (minimum > 0 ∧ Int.ofNat minimum ≤ input.offeredWage)) &&
    (!input.regulatedOccupation || input.required.all (fun req =>
      input.held.any (fun held => containsQualification req.toList held.toList)))

theorem demo_candidate_requires_open_slots_and_documented_wage_and_credentials
    (input : DemoCandidateInput) :
    demoCandidateEligible input = true ↔
      input.sameTenant = true ∧ input.laborCompliant = true ∧
      (input.status = "open" ∨ input.status = "") ∧ input.slots > 0 ∧
      (∃ minimum, input.minimumWage = some minimum ∧ minimum > 0 ∧
        Int.ofNat minimum ≤ input.offeredWage) ∧
      (input.regulatedOccupation = true → ∀ req ∈ input.required,
        ∃ held ∈ input.held, containsQualification req.toList held.toList = true) := by
  cases input with
  | mk sameTenant laborCompliant status slots minimumWage offeredWage regulatedOccupation required held =>
    cases minimumWage <;> cases regulatedOccupation <;>
      simp [demoCandidateEligible, Bool.and_eq_true, List.all_eq_true, List.any_eq_true, and_assoc]

structure ProductionCandidateInput where
  status : String
  staffStatus : String
  availableDay : Int
  commuteMinutes : Option Nat
  commuteLimit : Nat
  desiredWage : Nat
  maxPay : Nat
  regionalWage : Nat
  wageEffectiveDay : Int
  minPay : Nat
  required : List String
  verified : List String
  deriving Inhabited

/-- The remaining production gates after the scope, calendar, and labor checks. Dates are offsets from the order start. -/
def productionCandidateEligible (input : ProductionCandidateInput) : Bool :=
  decide (input.status = "open" ∧ input.staffStatus = "available" ∧ input.availableDay ≤ 0) &&
    (match input.commuteMinutes with
      | none => false
      | some minutes => decide (minutes ≤ input.commuteLimit)) &&
    decide (input.desiredWage ≤ input.maxPay ∧ input.wageEffectiveDay ≤ 0 ∧
      0 < input.regionalWage ∧ input.regionalWage ≤ input.minPay) &&
    input.required.all (fun code => input.verified.contains code)

theorem production_candidate_requires_available_qualified_staff_and_applicable_wage
    (input : ProductionCandidateInput) :
    productionCandidateEligible input = true ↔
      input.status = "open" ∧ input.staffStatus = "available" ∧ input.availableDay ≤ 0 ∧
      (∃ minutes, input.commuteMinutes = some minutes ∧ minutes ≤ input.commuteLimit) ∧
      input.desiredWage ≤ input.maxPay ∧ input.wageEffectiveDay ≤ 0 ∧
      0 < input.regionalWage ∧ input.regionalWage ≤ input.minPay ∧
      (∀ code ∈ input.required, code ∈ input.verified) := by
  rcases input with ⟨status, staffStatus, availableDay, commuteMinutes, commuteLimit, desiredWage,
    maxPay, regionalWage, wageEffectiveDay, minPay, required, verified⟩
  cases commuteMinutes <;> simp [productionCandidateEligible, Bool.and_eq_true, List.all_eq_true,
    List.contains_iff_mem, and_assoc]

def productionCandidateSearchWindow (eligible : Nat) (requested : Option Int) :
    Option (Int × Nat) :=
  if eligible ≤ 25000 then
    let limit := min 1000 (max 1 (requested.getD 500))
    some (limit, min eligible limit.toNat)
  else none

theorem production_candidate_search_admits_only_bounded_complete_windows
    (eligible : Nat) (requested : Option Int) (limit : Int) (returned : Nat) :
    productionCandidateSearchWindow eligible requested = some (limit, returned) ↔
      eligible ≤ 25000 ∧ limit = min 1000 (max 1 (requested.getD 500)) ∧
      returned = min eligible limit.toNat := by
  by_cases h : eligible ≤ 25000
  · change (if eligible ≤ 25000 then
          some (min 1000 (max 1 (requested.getD 500)),
            min eligible (min 1000 (max 1 (requested.getD 500))).toNat)
        else none) = _ ↔ _
    rw [if_pos h, Option.some.injEq, Prod.mk.injEq, iff_true_intro h, true_and]
    constructor
    · rintro ⟨rfl, rfl⟩
      exact ⟨rfl, rfl⟩
    · rintro ⟨rfl, rfl⟩
      exact ⟨rfl, rfl⟩
  · simp [productionCandidateSearchWindow, h]

/-- `none`: refuse; `some false`: return the unchanged snapshot; `some true`: insert. -/
def candidateScoreCapture (authorized : Bool) (prior : Option Bool) (population : Nat)
    (scored : Bool) : Option Bool :=
  if !authorized then none
  else match prior with
    | some true => some false
    | some false => none
    | none => if 0 < population ∧ population ≤ 25000 ∧ scored = true then some true else none

theorem candidate_capture_requires_scope_and_eligible_population
    (authorized : Bool) (prior : Option Bool) (population : Nat) (scored : Bool) :
    candidateScoreCapture authorized prior population scored = some true ↔
      authorized = true ∧ prior = none ∧ 0 < population ∧ population ≤ 25000 ∧ scored = true := by
  cases authorized <;> cases prior <;> simp [candidateScoreCapture] <;> split <;> simp_all

theorem candidate_capture_replay_requires_same_key_owner_and_pair
    (authorized : Bool) (prior : Option Bool) (population : Nat) (scored : Bool) :
    candidateScoreCapture authorized prior population scored = some false ↔
      authorized = true ∧ prior = some true := by
  cases authorized <;> cases prior <;> simp [candidateScoreCapture] <;> split <;> simp_all

structure CandidateEvaluationDecision where
  verdict : Option String
  reasonCode : Option String
  deriving DecidableEq

structure CandidateEvaluationRecord where
  decision : CandidateEvaluationDecision
  recordedAt : Nat

structure CandidateEvaluationScope where
  stableSnapshot : Bool := true
  currentRoute : Bool := true
  sameTenant : Bool := true
  activeTenant : Bool := true
  sameActor : Bool := true
  matchingRole : Bool := true
  activeMember : Bool := true
  assignedBranch : Bool := true
  ownsSnapshot : Bool := true
  orderInBranch : Bool := true
  staffInBranch : Bool := true

inductive CandidateEvaluationOutcome where
  | unstable
  | invalid
  | unavailable
  | conflict
  | inserted (record : CandidateEvaluationRecord)
  | replayed (record : CandidateEvaluationRecord)

def candidateEvaluationDecisionAllowed (decision : CandidateEvaluationDecision) : Bool :=
  [some "ACCEPT", some "MODIFY", some "REJECT"].contains decision.verdict &&
    [some "SKILL_FIT", some "COMMUTE", some "COMPENSATION", some "AVAILABILITY",
      some "VERIFIED_REQUIREMENTS"].contains decision.reasonCode

def candidateEvaluationScoped (scope : CandidateEvaluationScope) : Bool :=
  scope.currentRoute && scope.sameTenant && scope.activeTenant && scope.sameActor &&
    scope.matchingRole && scope.activeMember && scope.assignedBranch && scope.ownsSnapshot &&
    scope.orderInBranch && scope.staffInBranch

/-- A transition for one tenant/snapshot key. Only `inserted` adds a row; replay returns the stored record. -/
def candidateEvaluationStep (scope : CandidateEvaluationScope) (decision : CandidateEvaluationDecision)
    (prior : Option CandidateEvaluationRecord) (now : Nat) : CandidateEvaluationOutcome :=
  if !scope.stableSnapshot then .unstable
  else if !candidateEvaluationDecisionAllowed decision then .invalid
  else if !candidateEvaluationScoped scope then .unavailable
  else match prior with
    | none => .inserted ⟨decision, now⟩
    | some existing => if existing.decision = decision then .replayed existing else .conflict

theorem candidate_evaluation_inserts_only_a_scoped_valid_new_decision
    (scope : CandidateEvaluationScope) (decision : CandidateEvaluationDecision)
    (prior : Option CandidateEvaluationRecord) (now : Nat) (record : CandidateEvaluationRecord) :
    candidateEvaluationStep scope decision prior now = .inserted record ↔
      scope.stableSnapshot = true ∧ candidateEvaluationDecisionAllowed decision = true ∧
      candidateEvaluationScoped scope = true ∧ prior = none ∧ ⟨decision, now⟩ = record := by
  cases hs : scope.stableSnapshot <;> cases hv : candidateEvaluationDecisionAllowed decision <;>
    cases hc : candidateEvaluationScoped scope <;> cases prior <;>
    simp_all [candidateEvaluationStep] <;> split <;> simp_all

theorem candidate_evaluation_replays_exact_stored_decision_and_time
    (scope : CandidateEvaluationScope) (decision : CandidateEvaluationDecision)
    (prior : Option CandidateEvaluationRecord) (now : Nat) (record : CandidateEvaluationRecord) :
    candidateEvaluationStep scope decision prior now = .replayed record ↔
      scope.stableSnapshot = true ∧ candidateEvaluationDecisionAllowed decision = true ∧
      candidateEvaluationScoped scope = true ∧ prior = some record ∧ record.decision = decision := by
  cases hs : scope.stableSnapshot <;> cases hv : candidateEvaluationDecisionAllowed decision <;>
    cases hc : candidateEvaluationScoped scope <;> cases prior <;>
    simp_all [candidateEvaluationStep] <;> split <;> simp_all <;> intro h <;> cases h <;> assumption

theorem candidate_evaluation_conflicts_when_a_scoped_retry_changes_the_decision
    (scope : CandidateEvaluationScope) (decision : CandidateEvaluationDecision)
    (prior : Option CandidateEvaluationRecord) (now : Nat) :
    candidateEvaluationStep scope decision prior now = .conflict ↔
      scope.stableSnapshot = true ∧ candidateEvaluationDecisionAllowed decision = true ∧
      candidateEvaluationScoped scope = true ∧
      (∃ existing, prior = some existing ∧ existing.decision ≠ decision) := by
  cases hs : scope.stableSnapshot <;> cases hv : candidateEvaluationDecisionAllowed decision <;>
    cases hc : candidateEvaluationScoped scope <;> cases prior <;>
    simp_all [candidateEvaluationStep]

theorem candidate_evaluation_unavailable_does_not_depend_on_a_prior_decision
    (scope : CandidateEvaluationScope) (decision : CandidateEvaluationDecision)
    (prior : Option CandidateEvaluationRecord) (now : Nat) :
    candidateEvaluationStep scope decision prior now = .unavailable ↔
      scope.stableSnapshot = true ∧ candidateEvaluationDecisionAllowed decision = true ∧
      candidateEvaluationScoped scope = false := by
  cases hs : scope.stableSnapshot <;> cases hv : candidateEvaluationDecisionAllowed decision <;>
    cases hc : candidateEvaluationScoped scope <;> cases prior <;>
    simp_all [candidateEvaluationStep] <;> split <;> simp_all

end StaffMatchingSpec
