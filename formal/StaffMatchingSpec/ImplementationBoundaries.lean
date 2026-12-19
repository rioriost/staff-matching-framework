namespace StaffMatchingSpec

def productionAiPrivilegesAllowed (canWrite canApprove : Bool) : Bool :=
  !canWrite && !canApprove

theorem production_ai_privileges_require_read_only (canWrite canApprove : Bool) :
    productionAiPrivilegesAllowed canWrite canApprove = true ↔
      canWrite = false ∧ canApprove = false := by
  cases canWrite <;> cases canApprove <;> decide

structure AiReviewInput where
  currentSource : Bool
  sameJson : Bool
  sameEmbedding : Bool
  quarantined : Bool
  humanApproval : Bool
  jobOrder : Bool
  negativeDiscriminationFlag : Bool
  confidenceBp : Nat

def aiReviewAllowed (input : AiReviewInput) : Bool :=
  input.currentSource && input.sameJson && input.sameEmbedding &&
    (!input.quarantined || input.humanApproval) &&
    (!input.jobOrder || input.negativeDiscriminationFlag) &&
    decide (8500 ≤ input.confidenceBp ∧ input.confidenceBp ≤ 10000)

theorem ai_review_requires_current_exact_permitted_snapshot (input : AiReviewInput) :
    aiReviewAllowed input = true ↔
      input.currentSource = true ∧ input.sameJson = true ∧ input.sameEmbedding = true ∧
      (input.quarantined = true → input.humanApproval = true) ∧
      (input.jobOrder = true → input.negativeDiscriminationFlag = true) ∧
      8500 ≤ input.confidenceBp ∧ input.confidenceBp ≤ 10000 := by
  cases input with
  | mk currentSource sameJson sameEmbedding quarantined humanApproval jobOrder flag confidenceBp =>
    cases quarantined <;> cases jobOrder <;>
      simp [aiReviewAllowed, Bool.and_eq_true, and_assoc]

def signedScopeAllowed (signed headerTenantMatches queryTenantMatches roleMatches : Bool) : Bool :=
  signed && headerTenantMatches && queryTenantMatches && roleMatches

theorem signed_scope_requires_verified_claims
    (signed headerTenantMatches queryTenantMatches roleMatches : Bool) :
    signedScopeAllowed signed headerTenantMatches queryTenantMatches roleMatches = true ↔
      signed = true ∧ headerTenantMatches = true ∧ queryTenantMatches = true ∧ roleMatches = true := by
  cases signed <;> cases headerTenantMatches <;> cases queryTenantMatches <;> cases roleMatches <;> decide

def assignmentLoadsAllowed (staffLoads : List Nat) (jobLoadsAndCaps : List (Nat × Nat)) : Bool :=
  staffLoads.all (fun load => load ≤ 1) &&
    jobLoadsAndCaps.all (fun (load, cap) => load ≤ cap)

theorem assignment_loads_respect_capacity (staffLoads : List Nat) (jobLoadsAndCaps : List (Nat × Nat)) :
    assignmentLoadsAllowed staffLoads jobLoadsAndCaps = true ↔
      (∀ load ∈ staffLoads, load ≤ 1) ∧ (∀ pair ∈ jobLoadsAndCaps, pair.1 ≤ pair.2) := by
  simp [assignmentLoadsAllowed, List.all_eq_true]

private def maxObjectiveDigit (digits : List Nat) : Nat :=
  digits.max?.getD 0

private theorem maxObjectiveDigit_spec (digits : List Nat) (nonempty : digits ≠ []) :
    maxObjectiveDigit digits ∈ digits ∧ ∀ n ∈ digits, n ≤ maxObjectiveDigit digits := by
  cases h : digits.max? with
  | none => exact (nonempty (List.max?_eq_none_iff.mp h)).elim
  | some maximum =>
    have eqOr (a b : Nat) : max a b = a ∨ max a b = b :=
      (Nat.le_total a b).elim (fun h => Or.inr (Nat.max_eq_right h))
        (fun h => Or.inl (Nat.max_eq_left h))
    simpa [maxObjectiveDigit, h] using
      (List.max?_eq_some_iff Nat.le_refl eqOr (fun _ _ _ => Nat.max_le)).mp h

/-- Maximize the number of assignments first, then the sum of their utilities. -/
def bestAssignmentObjective (feasible : List (Nat × Nat)) : Nat × Nat :=
  let card := maxObjectiveDigit (feasible.map Prod.fst)
  let tied := feasible.filter (fun choice => choice.1 == card)
  (card, maxObjectiveDigit (tied.map Prod.snd))

theorem best_assignment_attains_lexicographic_maximum (feasible : List (Nat × Nat))
    (nonempty : feasible ≠ []) :
    let best := bestAssignmentObjective feasible
    best ∈ feasible ∧
      ∀ choice ∈ feasible, choice.1 ≤ best.1 ∧ (choice.1 = best.1 → choice.2 ≤ best.2) := by
  let card := maxObjectiveDigit (feasible.map Prod.fst)
  let tied := feasible.filter (fun choice => choice.1 == card)
  obtain ⟨cardMember, cardBound⟩ := maxObjectiveDigit_spec (feasible.map Prod.fst)
    (fun h => nonempty (List.map_eq_nil_iff.mp h))
  obtain ⟨candidate, candidateMember, candidateCard⟩ := List.mem_map.mp cardMember
  have tiedNonempty : tied ≠ [] := List.ne_nil_of_mem
    (List.mem_filter.mpr ⟨candidateMember, by simpa using candidateCard⟩)
  obtain ⟨utilityMember, utilityBound⟩ := maxObjectiveDigit_spec (tied.map Prod.snd)
    (fun h => tiedNonempty (List.map_eq_nil_iff.mp h))
  obtain ⟨best, bestTied, bestUtility⟩ := List.mem_map.mp utilityMember
  obtain ⟨bestMember, bestCard⟩ := List.mem_filter.mp bestTied
  change (card, maxObjectiveDigit (tied.map Prod.snd)) ∈ feasible ∧ _
  refine ⟨?_, ?_⟩
  · have eqPair : best = (card, maxObjectiveDigit (tied.map Prod.snd)) :=
      Prod.ext (by simpa using bestCard) bestUtility
    exact eqPair ▸ bestMember
  · intro choice member
    refine ⟨cardBound _ (List.mem_map.mpr ⟨choice, member, rfl⟩), ?_⟩
    intro equal
    have choiceTied : choice ∈ tied := List.mem_filter.mpr ⟨member, by simpa using equal⟩
    exact utilityBound _ (List.mem_map.mpr ⟨choice, choiceTied, rfl⟩)

end StaffMatchingSpec
