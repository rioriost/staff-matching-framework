namespace StaffMatchingSpec

/-- Projection onto the current revision; older staged rows remain stored but cannot be published. -/
structure PublicationState where
  revision : Nat
  staged : Bool
  reviewed : Bool
  deriving DecidableEq

inductive PublicationAction where
  | stage (revision : Nat)
  | approve (revision : Nat)
  | editPayload
  | editSource
  | rollbackRevision
  deriving DecidableEq

def publicationStep (state : PublicationState) (action : PublicationAction) : Bool × PublicationState :=
  match action with
  | .stage revision =>
    if revision = state.revision ∧ state.staged = false then
      (true, { state with staged := true, reviewed := false })
    else (false, state)
  | .approve revision =>
    if revision = state.revision ∧ state.staged = true then
      (true, { state with reviewed := true })
    else (false, state)
  | .editPayload =>
    if state.staged then (true, { state with reviewed := false }) else (false, state)
  | .editSource => (true, ⟨state.revision + 1, false, false⟩)
  | .rollbackRevision => (false, state)

def publishedRevision (state : PublicationState) : Option Nat :=
  if state.staged && state.reviewed then some state.revision else none

theorem visible_artifact_requires_current_review (state : PublicationState) (revision : Nat) :
    publishedRevision state = some revision ↔
      state.staged = true ∧ state.reviewed = true ∧ state.revision = revision := by
  cases state with
  | mk r staged reviewed => cases staged <;> cases reviewed <;> simp [publishedRevision]

theorem source_or_payload_edit_requires_fresh_review (state : PublicationState) :
    publishedRevision (publicationStep state .editSource).2 = none ∧
    ((publicationStep state .editPayload).1 = true →
      publishedRevision (publicationStep state .editPayload).2 = none) := by
  cases state with
  | mk revision staged reviewed => cases staged <;> simp [publicationStep, publishedRevision]

theorem rejected_publication_transition_does_not_mutate (state : PublicationState)
    (action : PublicationAction) :
    (publicationStep state action).1 = false → (publicationStep state action).2 = state := by
  cases action <;> simp [publicationStep] <;> split <;> simp

theorem publication_review_cannot_skip_current_staging (state : PublicationState) (revision : Nat) :
    (publicationStep state (.approve revision)).1 = true ↔
      revision = state.revision ∧ state.staged = true := by
  by_cases h : revision = state.revision ∧ state.staged = true <;> simp [publicationStep, h]

end StaffMatchingSpec
