import Lean

namespace StaffMatchingSpec.AuditChain

structure Record (Payload : Type) where
  tenant : String
  seq : Nat
  prevHash : String
  payload : Payload
  currentHash : String

-- The digest is an input to the model, not a cryptographic assumption. Payload
-- stands for the other bound metadata (including time). The proof does not
-- establish SHA-256 security, durable retention, or an externally anchored tip.
abbrev Digest (Payload : Type) := String → Nat → String → Payload → String

def genesis : String := String.mk (List.replicate 64 '0')

def recordDigest (digest : Digest Payload) (row : Record Payload) : String :=
  digest row.tenant row.seq row.prevHash row.payload

def tip (previous : String) : List (Record Payload) → String
  | [] => previous
  | row :: rest => tip row.currentHash rest

private def verifyFrom (digest : Digest Payload) (tenant : String) :
    Nat → String → List (Record Payload) → Bool
  | _, _, [] => true
  | next, previous, row :: rest =>
      decide (row.tenant = tenant ∧ row.seq = next ∧ row.prevHash = previous ∧
        row.currentHash = recordDigest digest row) &&
      verifyFrom digest tenant (next + 1) row.currentHash rest

def verify (digest : Digest Payload) (tenant : String) (chain : List (Record Payload)) : Bool :=
  verifyFrom digest tenant 1 genesis chain

def nextRecord (digest : Digest Payload) (tenant : String) (chain : List (Record Payload))
    (payload : Payload) : Record Payload :=
  let seq := chain.length + 1
  let previous := tip genesis chain
  ⟨tenant, seq, previous, payload, digest tenant seq previous payload⟩

def append (digest : Digest Payload) (tenant : String) (chain : List (Record Payload))
    (payload : Payload) : List (Record Payload) :=
  chain ++ [nextRecord digest tenant chain payload]

abbrev Ledger (Payload : Type) := String → List (Record Payload)

def appendFor (digest : Digest Payload) (ledger : Ledger Payload) (tenant : String)
    (payload : Payload) : Ledger Payload :=
  fun scope => if scope = tenant then append digest tenant (ledger tenant) payload else ledger scope

private theorem verifyFrom_append_iff (digest : Digest Payload) (tenant : String)
    (before after : List (Record Payload)) (next : Nat) (previous : String) :
    verifyFrom digest tenant next previous (before ++ after) = true ↔
      verifyFrom digest tenant next previous before = true ∧
        verifyFrom digest tenant (next + before.length) (tip previous before) after = true := by
  induction before generalizing next previous with
  | nil => simp [verifyFrom, tip]
  | cons row rest ih =>
    simp only [List.cons_append, List.length_cons, tip, verifyFrom, Bool.and_eq_true]
    rw [show rest.append after = rest ++ after from rfl, ih (next + 1) row.currentHash, and_assoc]
    rw [show next + 1 + rest.length = next + (rest.length + 1) by omega]

theorem audit_verified_position_has_sequence_and_predecessor (digest : Digest Payload)
    (tenant : String) (before after : List (Record Payload)) (row : Record Payload)
    (verified : verify digest tenant (before ++ row :: after) = true) :
    row.tenant = tenant ∧ row.seq = before.length + 1 ∧ row.prevHash = tip genesis before ∧
      row.currentHash = recordDigest digest row := by
  have last := ((verifyFrom_append_iff digest tenant before (row :: after) 1 genesis).mp verified).2
  simp only [verifyFrom, Bool.and_eq_true, decide_eq_true_eq] at last
  simpa [Nat.add_comm] using last.1

theorem audit_next_record_uses_sequence_and_tip (digest : Digest Payload) (tenant : String)
    (chain : List (Record Payload)) (payload : Payload) :
    nextRecord digest tenant chain payload =
      ⟨tenant, chain.length + 1, tip genesis chain, payload,
        digest tenant (chain.length + 1) (tip genesis chain) payload⟩ := rfl

theorem audit_append_verifies_iff (digest : Digest Payload) (tenant : String)
    (chain : List (Record Payload)) (payload : Payload) :
    verify digest tenant (append digest tenant chain payload) = true ↔
      verify digest tenant chain = true := by
  unfold verify append
  rw [verifyFrom_append_iff]
  simp [verifyFrom, nextRecord, recordDigest, Nat.add_comm]

theorem audit_append_preserves_other_tenant (digest : Digest Payload) (ledger : Ledger Payload)
    (tenant scope : String) (payload : Payload) (different : scope ≠ tenant) :
    appendFor digest ledger tenant payload scope = ledger scope := by
  simp [appendFor, different]

theorem audit_append_preserves_ledger_integrity (digest : Digest Payload) (ledger : Ledger Payload)
    (tenant : String) (payload : Payload) (verified : ∀ scope, verify digest scope (ledger scope) = true) :
    ∀ scope, verify digest scope (appendFor digest ledger tenant payload scope) = true := by
  intro scope
  by_cases same : scope = tenant
  · subst scope
    simp [appendFor, audit_append_verifies_iff, verified]
  · rw [audit_append_preserves_other_tenant digest ledger tenant scope payload same]
    exact verified scope

-- An unanchored verifier cannot distinguish a valid prefix from a complete log.
theorem audit_verified_prefix_remains_valid (digest : Digest Payload) (tenant : String)
    (before after : List (Record Payload))
    (verified : verify digest tenant (before ++ after) = true) :
    verify digest tenant before = true :=
  ((verifyFrom_append_iff digest tenant before after 1 genesis).mp verified).1

end StaffMatchingSpec.AuditChain
