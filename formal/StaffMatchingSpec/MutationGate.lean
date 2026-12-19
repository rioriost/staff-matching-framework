import Std

namespace StaffMatchingSpec.MutationGate

/-- G2-3/G3-2 observations derived from raw mutation outcomes. The native verifier
    checks outcome validity and mutant identities before supplying these counts. -/
structure MutationObservation where
  commit_matches : Bool
  baseline_success : Bool
  inventory_consistent : Bool
  unique_mutants : Bool
  caught : Nat
  missed : Nat
  timeout : Nat
  unviable : Nat

def viableMutants (o : MutationObservation) : Nat :=
  o.caught + o.missed + o.timeout

def mutationPasses (o : MutationObservation) : Bool :=
  decide (o.commit_matches = true ∧ o.baseline_success = true ∧
    o.inventory_consistent = true ∧ o.unique_mutants = true ∧
    0 < viableMutants o ∧ viableMutants o * 90 ≤ o.caught * 100)

theorem mutation_passes_iff (o : MutationObservation) :
    mutationPasses o = true ↔
      o.commit_matches = true ∧ o.baseline_success = true ∧
      o.inventory_consistent = true ∧ o.unique_mutants = true ∧
      0 < viableMutants o ∧ viableMutants o * 90 ≤ o.caught * 100 := by
  simp [mutationPasses]

theorem additional_timeouts_cannot_turn_failure_into_pass (o : MutationObservation) (extra : Nat)
    (passes : mutationPasses { o with timeout := o.timeout + extra } = true) :
    mutationPasses o = true := by
  rcases (mutation_passes_iff _).mp passes with ⟨commit, baseline, inventory, unique, nonempty, score⟩
  simp only [viableMutants] at nonempty score
  refine (mutation_passes_iff o).mpr ⟨commit, baseline, inventory, unique, ?_, ?_⟩ <;>
    unfold viableMutants <;> omega

theorem unviable_does_not_change_mutation_gate (o : MutationObservation) (unviable : Nat) :
    mutationPasses { o with unviable := unviable } = mutationPasses o := by
  rfl

end StaffMatchingSpec.MutationGate
