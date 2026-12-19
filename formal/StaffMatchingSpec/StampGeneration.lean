namespace StaffMatchingSpec.StampGeneration

structure Placement where
  generation : Nat
  shared : Bool
  deriving DecidableEq

/-- The SQL lock admits only a matching positive generation in shared mode. -/
def admits (placement : Option Placement) (expected : Nat) : Bool :=
  match placement with
  | none => false
  | some p => p.shared && decide (0 < expected ∧ expected = p.generation)

def routes (sharedStamp legacy : Bool) (placement : Option Placement) (expected : Nat) : Bool :=
  sharedStamp && admits placement (if legacy then 1 else expected)

theorem admitted_generation (placement : Option Placement) (expected : Nat) :
    admits placement expected = true ↔ placement = some ⟨expected, true⟩ ∧ 0 < expected := by
  cases placement with
  | none => simp [admits]
  | some p =>
    rcases p with ⟨generation, shared⟩
    cases shared with
    | false => simp [admits]
    | true =>
      simp [admits]
      exact ⟨fun ⟨pos, same⟩ => ⟨same.symm, pos⟩, fun ⟨same, pos⟩ => ⟨pos, same.symm⟩⟩

theorem legacy_only_initial (placement : Option Placement) (expected : Nat) :
    routes true true placement expected = true ↔ placement = some ⟨1, true⟩ := by
  simp [routes, admitted_generation]

/-- One local authority row. Holders stand for admitted SQL transactions;
    their reads and writes are ordered by the same lock. The model also admits
    larger natural generations; SQL overflow aborts rather than wrapping. -/
structure Authority where
  placement : Option Placement
  floor : Nat
  holders : List (Nat × Nat)

inductive Action where
  | acquire (transaction generation : Nat)
  | read (transaction generation : Nat)
  | write (transaction generation : Nat)
  | release (transaction generation : Nat)
  | replace (next : Placement)
  | remove

inductive Step : Authority → Action → Authority → Prop where
  | acquire (fresh : ∀ prior, (tx, prior) ∉ s.holders) (h : admits s.placement g = true) :
      Step s (.acquire tx g) {s with holders := (tx, g) :: s.holders}
  | read (h : (tx, g) ∈ s.holders) : Step s (.read tx g) s
  | write (h : (tx, g) ∈ s.holders) : Step s (.write tx g) s
  | release (h : (tx, g) ∈ s.holders) :
      Step s (.release tx g) {s with holders := s.holders.erase (tx, g)}
  | replace (h : s.holders = []) (fresh : s.floor < p.generation) :
      Step s (.replace p) ⟨some p, p.generation, []⟩
  | remove (h : s.holders = []) : Step s .remove {s with placement := none}

inductive History : Authority → Authority → Prop where
  | refl : History s s
  | snoc : History s t → Step t action u → History s u

/-- A transaction admitted while any holder remains cannot overlap a placement change. -/
theorem held_step_preserves_placement (step : Step s action t) (held : (tx, g) ∈ s.holders) :
    t.placement = s.placement := by
  cases step with
  | replace h _ => simp [h] at held
  | remove h => simp [h] at held
  | _ => rfl

theorem no_unheld_read_or_write (step : Step s action t)
    (access : action = .read tx g ∨ action = .write tx g) : (tx, g) ∈ s.holders := by
  rcases access with rfl | rfl
  · cases step with | read h => exact h
  · cases step with | write h => exact h

def holdersAdmitted (s : Authority) : Prop :=
  ∀ pair ∈ s.holders, admits s.placement pair.2 = true

theorem history_preserves_admitted_holders (history : History s t) (start : holdersAdmitted s) :
    holdersAdmitted t := by
  induction history with
  | refl => exact start
  | snoc _ step ih =>
    cases step with
    | acquire _ admitted =>
      intro pair member
      rcases List.mem_cons.mp member with same | previous
      · cases same; exact admitted
      · exact ih pair previous
    | release =>
      intro pair member
      exact ih pair (List.mem_of_mem_erase member)
    | replace => intro _ member; cases member
    | remove empty => intro _ member; simp [empty] at member
    | _ => exact ih

theorem only_admitted_generation_can_read_or_write (history : History s t) (start : holdersAdmitted s)
    (step : Step t action u) (access : action = .read tx g ∨ action = .write tx g) :
    admits t.placement g = true :=
  history_preserves_admitted_holders history start (tx, g) (no_unheld_read_or_write step access)

theorem history_floor_monotone (history : History s t) : s.floor ≤ t.floor := by
  induction history with
  | refl => exact Nat.le_refl _
  | snoc _ step ih =>
    apply Nat.le_trans ih
    cases step with
    | replace _ fresh => exact Nat.le_of_lt fresh
    | _ => exact Nat.le_refl _

def synchronized (s : Authority) : Prop :=
  ∀ p, s.placement = some p → p.generation = s.floor

theorem synchronized_history (history : History s t) (start : synchronized s) :
    synchronized t := by
  induction history with
  | refl => exact start
  | snoc _ step ih =>
    cases step with
    | replace => intro _ same; cases same; rfl
    | remove => intro _ same; cases same
    | _ => exact ih

theorem stale_after_history (history : History s t) (start : synchronized s)
    (old : expected < s.floor) : admits t.placement expected = false := by
  cases h : admits t.placement expected with
  | false => rfl
  | true =>
    have same := (admitted_generation t.placement expected).mp h
    have equal : expected = t.floor := synchronized_history history start _ same.1
    exact False.elim ((Nat.ne_of_lt (Nat.lt_of_lt_of_le old (history_floor_monotone history))) equal)

/-- A delete retains the floor. Even across intervening steps, a replacement
    cannot revive any generation at or below that floor. -/
theorem replacement_rejects_old_generation (history : History s t)
    (replacement : Step t (.replace p) u) (old : expected ≤ s.floor) :
    admits u.placement expected = false := by
  cases replacement with
  | replace _ fresh =>
    have lt := Nat.lt_of_le_of_lt (Nat.le_trans old (history_floor_monotone history)) fresh
    cases h : admits (some p) expected with
    | false => rfl
    | true =>
      have same := (admitted_generation (some p) expected).mp h
      have equal : p.generation = expected := congrArg Placement.generation (Option.some.inj same.1)
      exact False.elim ((Nat.ne_of_lt lt) equal.symm)

end StaffMatchingSpec.StampGeneration
