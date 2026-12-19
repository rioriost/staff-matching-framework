namespace StaffMatchingSpec.RecoveryReconciliation

inductive Reason where
  | missingHorizonDb
  | unverifiedHorizonDb
  | missingBlob
  | missingOneLake
  | blobMismatch
  | oneLakeMismatch
  deriving DecidableEq

/-- Classify one contract after control-plane admission for a single tenant, recovery,
    and generation. Blob and OneLake snapshots are trusted and complete. The Horizon DB
    fingerprint is ignored without a signed reference row. -/
def classify (horizonPresent : Bool) (horizon blob onelake : Option Nat) : Option Reason :=
  match horizonPresent, horizon, blob, onelake with
  | false, _, none, none => none
  | false, _, _, _ => some .missingHorizonDb
  | true, none, _, _ => some .unverifiedHorizonDb
  | true, some _, none, _ => some .missingBlob
  | true, some _, some _, none => some .missingOneLake
  | true, some h, some b, some o =>
    if b ≠ h then some .blobMismatch
    else if o ≠ h then some .oneLakeMismatch
    else none

/-- No quarantine for a contract with a Horizon DB reference row, not one absent everywhere. -/
def cleanPresent (horizonPresent : Bool) (horizon blob onelake : Option Nat) : Prop :=
  horizonPresent = true ∧ classify horizonPresent horizon blob onelake = none

variable {horizonPresent : Bool} {horizon blob onelake : Option Nat}

theorem missing_horizondb_iff :
    classify horizonPresent horizon blob onelake = some .missingHorizonDb ↔
      horizonPresent = false ∧ (blob ≠ none ∨ onelake ≠ none) := by
  cases horizonPresent <;> cases horizon <;> cases blob <;> cases onelake <;>
    simp [classify] <;> split <;> simp_all <;> split <;> simp_all

theorem unverified_horizondb_iff :
    classify horizonPresent horizon blob onelake = some .unverifiedHorizonDb ↔
      horizonPresent = true ∧ horizon = none := by
  cases horizonPresent <;> cases horizon <;> cases blob <;> cases onelake <;>
    simp [classify] <;> split <;> simp_all <;> split <;> simp_all

theorem missing_blob_iff :
    classify horizonPresent horizon blob onelake = some .missingBlob ↔
      horizonPresent = true ∧ horizon ≠ none ∧ blob = none := by
  cases horizonPresent <;> cases horizon <;> cases blob <;> cases onelake <;>
    simp [classify] <;> split <;> simp_all <;> split <;> simp_all

theorem missing_onelake_iff :
    classify horizonPresent horizon blob onelake = some .missingOneLake ↔
      horizonPresent = true ∧ horizon ≠ none ∧ blob ≠ none ∧ onelake = none := by
  cases horizonPresent <;> cases horizon <;> cases blob <;> cases onelake <;>
    simp [classify] <;> split <;> simp_all <;> split <;> simp_all

theorem blob_mismatch_iff :
    classify horizonPresent horizon blob onelake = some .blobMismatch ↔
      horizonPresent = true ∧ horizon ≠ none ∧ blob ≠ none ∧ onelake ≠ none ∧
        blob ≠ horizon := by
  cases horizonPresent <;> cases horizon <;> cases blob <;> cases onelake <;>
    simp [classify] <;> split <;> simp_all <;> split <;> simp_all

theorem onelake_mismatch_iff :
    classify horizonPresent horizon blob onelake = some .oneLakeMismatch ↔
      horizonPresent = true ∧ horizon ≠ none ∧ blob ≠ none ∧ onelake ≠ none ∧
        blob = horizon ∧ onelake ≠ horizon := by
  cases horizonPresent <;> cases horizon <;> cases blob <;> cases onelake <;>
    simp [classify] <;> split <;> simp_all <;> split <;> simp_all

theorem absent_horizon_no_reason_iff :
    classify false horizon blob onelake = none ↔ blob = none ∧ onelake = none := by
  cases horizon <;> cases blob <;> cases onelake <;> simp [classify]

theorem clean_present_iff :
    cleanPresent horizonPresent horizon blob onelake ↔
      horizonPresent = true ∧
        ∃ fingerprint, horizon = some fingerprint ∧ blob = some fingerprint ∧
          onelake = some fingerprint := by
  cases horizonPresent <;> cases horizon <;> cases blob <;> cases onelake <;>
    simp [cleanPresent, classify] <;> split <;> simp_all <;> split <;> simp_all

theorem quarantined_not_clean {reason : Reason}
    (quarantined : classify horizonPresent horizon blob onelake = some reason) :
    ¬ cleanPresent horizonPresent horizon blob onelake := by
  simp [cleanPresent, quarantined]

structure Scope where
  tenantId : String
  recoveryId : String
  generation : Nat
  deriving DecidableEq

structure Envelope where
  scope : Scope
  complete : Bool
  validated : Bool

/-- Completeness and validation are observations, not proofs of the underlying protocol. -/
def admits (request : Scope) (blob onelake : Envelope) (localGeneration : Option Nat) : Bool :=
  decide (0 < request.generation ∧ localGeneration = some request.generation ∧
    blob.scope = request ∧ onelake.scope = request) &&
    blob.complete && blob.validated && onelake.complete && onelake.validated

theorem admission_iff (request : Scope) (blob onelake : Envelope) (localGeneration : Option Nat) :
    admits request blob onelake localGeneration = true ↔
      0 < request.generation ∧ localGeneration = some request.generation ∧
      (blob.scope.tenantId = request.tenantId ∧ blob.scope.recoveryId = request.recoveryId ∧
        blob.scope.generation = request.generation) ∧
      (onelake.scope.tenantId = request.tenantId ∧ onelake.scope.recoveryId = request.recoveryId ∧
        onelake.scope.generation = request.generation) ∧
      blob.complete = true ∧ blob.validated = true ∧
      onelake.complete = true ∧ onelake.validated = true := by
  rcases request with ⟨tenant, recovery, generation⟩
  rcases blob with ⟨⟨blobTenant, blobRecovery, blobGeneration⟩, blobComplete, blobValidated⟩
  rcases onelake with ⟨⟨lakeTenant, lakeRecovery, lakeGeneration⟩, lakeComplete, lakeValidated⟩
  simp [admits, Bool.and_eq_true, and_assoc]

/-- Comparison uses canonical inventory digests, not the row order supplied by a collector. -/
def admitsReplay (stored : Option (Nat × Nat × Nat)) (observed : Nat × Nat × Nat) : Bool :=
  decide (stored = none ∨ stored = some observed)

theorem admitted_replay_preserves_evidence {horizon blob onelake h b o : Nat} :
    admitsReplay (some (horizon, blob, onelake)) (h, b, o) = true ↔
      horizon = h ∧ blob = b ∧ onelake = o := by
  simp [admitsReplay]

theorem first_observation_is_not_a_replay (observed : Nat × Nat × Nat) :
    admitsReplay none observed = true := by
  simp [admitsReplay]

end StaffMatchingSpec.RecoveryReconciliation
