namespace StaffMatchingSpec

def productionAiPrivilegesAllowed (canWrite canApprove : Bool) : Bool :=
  !canWrite && !canApprove

theorem production_ai_privileges_require_read_only (canWrite canApprove : Bool) :
    productionAiPrivilegesAllowed canWrite canApprove = true ↔
      canWrite = false ∧ canApprove = false := by
  cases canWrite <;> cases canApprove <;> decide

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

end StaffMatchingSpec
