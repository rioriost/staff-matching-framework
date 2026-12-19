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

namespace CrossDatabase

inductive LocalPhase where
  | waiting | changing | committed
  deriving DecidableEq

/-- The receipt is authenticated for this particular preconfigured plan.
    Verification and activation model fresh manifest comparisons, not fingerprint
    computation or replication. -/
structure State where
  source : LocalPhase := .waiting
  target : LocalPhase := .waiting
  holders : Nat := 0
  receipt : Bool := false
  verified : Bool := false

inductive Event where
  | acquire | release | beginFence | commitFence | exportReceipt
  | verifyCopy (manifestsMatch : Bool)
  | beginActivation (manifestsMatch : Bool)
  | commitActivation | restartFromDurable

def sourceOpen (s : State) : Bool := decide (s.source = .waiting)
def targetOpen (s : State) : Bool := decide (s.target = .committed)

def advance (s : State) (event : Event) : Option State :=
  match event with
  | .acquire =>
      if s.source = .waiting then some {s with holders := s.holders + 1} else none
  | .release =>
      if s.holders > 0 then some {s with holders := s.holders - 1} else none
  | .beginFence =>
      if s.source = .waiting ∧ s.holders = 0 then some {s with source := .changing} else none
  | .commitFence =>
      if s.source = .changing then some {s with source := .committed} else none
  | .exportReceipt =>
      if s.source = .committed then some {s with receipt := true} else none
  | .verifyCopy manifestsMatch =>
      if s.receipt && manifestsMatch then some {s with verified := true} else none
  | .beginActivation manifestsMatch =>
      if s.target = .waiting ∧ s.receipt = true ∧ s.verified = true ∧ manifestsMatch = true then
        some {s with target := .changing} else none
  | .commitActivation =>
      if s.target = .changing then some {s with target := .committed} else none
  | .restartFromDurable =>
      some {s with
        holders := 0
        source := if s.source = .changing then .waiting else s.source
        target := if s.target = .changing then .waiting else s.target}

def safe (s : State) : Prop :=
  (s.receipt = true → s.source = .committed) ∧
  (s.verified = true → s.receipt = true) ∧
  (s.target ≠ .waiting → s.verified = true) ∧
  (s.holders > 0 → s.source = .waiting)

theorem verify_copy_requires_receipt_and_manifest_match
    (step : advance s (.verifyCopy manifestsMatch) = some next) :
    s.receipt = true ∧ manifestsMatch = true ∧ next.verified = true := by
  cases sReceipt : s.receipt <;> cases manifestsMatch <;> simp_all [advance]
  cases step
  rfl

example : advance {} (.verifyCopy true) = none := rfl
example : advance {source := .committed, receipt := true} (.verifyCopy false) = none := rfl

theorem activation_requires_current_manifest_match
    (step : advance s (.beginActivation manifestsMatch) = some next) :
    s.receipt = true ∧ s.verified = true ∧ manifestsMatch = true := by
  simp only [advance] at step
  split at step
  next ready => exact ready.2
  next => contradiction

example :
    ([.beginFence, .commitFence, .exportReceipt, .verifyCopy true, .beginActivation false] : List Event).foldlM
      advance {} = none := rfl

theorem empty_safe : safe {} := by simp [safe]

theorem step_preserves_safety (ok : safe s) (step : advance s event = some next) : safe next := by
  rcases ok with ⟨receipt, verified, target, holders⟩
  cases event <;> simp only [advance] at step
  all_goals try split at step <;> try contradiction
  all_goals cases step
  all_goals simp_all [safe]

inductive Reachable : State → Prop where
  | start : Reachable {}
  | step : Reachable s → advance s event = some next → Reachable next

theorem reachable_safe (path : Reachable s) : safe s := by
  induction path with
  | start => exact empty_safe
  | step _ follows previous => exact step_preserves_safety previous follows

theorem fence_waits_for_holders (held : s.holders > 0) :
    advance s .beginFence = none := by
  simp [advance, Nat.ne_of_gt held]

theorem target_open_requires_committed_source (path : Reachable s) (target : targetOpen s = true) :
    s.source = .committed ∧ s.verified = true := by
  have targetCommitted : s.target = .committed := of_decide_eq_true target
  have ⟨receipt, verified, targetReady, _⟩ := reachable_safe path
  have ready := targetReady (by rw [targetCommitted]; decide)
  exact ⟨receipt (verified ready), ready⟩

theorem source_fence_irrevocable (closed : s.source = .committed)
    (step : advance s event = some next) : next.source = .committed := by
  cases event <;> simp only [advance, closed, reduceCtorEq, false_and, if_false, if_true] at step
  all_goals try split at step <;> try contradiction
  all_goals cases step
  all_goals rfl

theorem failed_handoff_does_not_reopen_source (closed : s.source = .committed)
    (pending : s.target = .changing) (recover : advance s .restartFromDurable = some next) :
    sourceOpen next = false ∧ targetOpen next = false := by
  cases recover
  simp [advance, sourceOpen, targetOpen, closed, pending]

end CrossDatabase

namespace Routing

structure Authority where
  stampId : String
  dedicatedTenant : Option String

structure ActiveTarget where
  tenant : String
  authority : String
  generation : Nat

def canonicalAuthorityId (stamp : String) : Bool :=
  let chars := stamp.toList
  chars.length == 36 && chars.enum.all (fun (index, char) =>
    if index ∈ [8, 13, 18, 23] then char == '-' else "0123456789abcdef".contains char)

def stampMatches (config : Option Authority) (active : List ActiveTarget)
    (tenant stamp : String) (generation : Nat) : Bool :=
  if stamp = "shared" then
    ((config.bind (·.dedicatedTenant)).isNone) && active.isEmpty
  else
    match config with
    | none => false
    | some a =>
      canonicalAuthorityId stamp && decide (a.dedicatedTenant = some tenant ∧ a.stampId = stamp) &&
      active.any (fun p => decide (p.tenant = tenant ∧ p.authority = stamp ∧ p.generation = generation))

/-- A dedicated target still uses its local RLS relation fence; its distinct
    identity and tenant come from its database authority and active plan. -/
def allows (placement : Option Placement) (config : Option Authority) (active : List ActiveTarget)
    (tenant stamp : String) (generation : Nat) : Bool :=
  admits placement generation && stampMatches config active tenant stamp generation

theorem routed_generation_is_current (allowed : allows placement config active tenant stamp generation = true) :
    placement = some ⟨generation, true⟩ ∧ 0 < generation := by
  simp only [allows, Bool.and_eq_true] at allowed
  exact (admitted_generation placement generation).mp allowed.1

theorem routed_claim_matches_stamp (allowed : allows placement config active tenant stamp generation = true) :
    stampMatches config active tenant stamp generation = true := by
  simp only [allows, Bool.and_eq_true] at allowed
  exact allowed.2

theorem shared_routes_only_without_dedication_or_activation :
    allows placement config active tenant "shared" generation = true ↔
      admits placement generation = true ∧
      config.bind (·.dedicatedTenant) = none ∧ active = [] := by
  cases config <;> cases active <;> simp [allows, stampMatches]

theorem dedicated_routes_require_bound_authority_and_target (dedicated : stamp ≠ "shared") :
    allows placement config active tenant stamp generation = true ↔
      admits placement generation = true ∧ canonicalAuthorityId stamp = true ∧
      ∃ a, config = some a ∧ a.dedicatedTenant = some tenant ∧ a.stampId = stamp ∧
        ∃ p ∈ active, p.tenant = tenant ∧ p.authority = stamp ∧ p.generation = generation := by
  cases config <;>
    simp [allows, stampMatches, dedicated, List.any_eq_true, and_assoc]

end Routing

namespace Publication

structure PreparedSource where
  authority : String
  generation : Nat
  sourceReady : Bool
  verifyLocalCopy : Bool

/-- Identity eligibility is the PostgreSQL catalog check for each tenant relation.
    This decision models preparation, not the operation of the publication. -/
def admitsPublication (writer logicalWal : Bool) (placement : Option Placement)
    (plan : Option PreparedSource) (authority : Option Routing.Authority)
    (eligibleIdentities : List Bool) : Bool :=
  match plan, authority with
  | some p, some a =>
      writer && logicalWal && admits placement p.generation && p.sourceReady && p.verifyLocalCopy &&
        decide (a.stampId = p.authority ∧ a.dedicatedTenant = none) &&
        !eligibleIdentities.isEmpty && eligibleIdentities.all id
  | _, _ => false

def selectsTenantRow (plannedTenant rowTenant : String) : Bool :=
  decide (rowTenant = plannedTenant)

theorem admitted_publication_requires_prepared_shared_source :
    admitsPublication writer logicalWal placement plan authority eligibleIdentities = true ↔
      writer = true ∧ logicalWal = true ∧
      ∃ p a, plan = some p ∧ authority = some a ∧
        (placement = some ⟨p.generation, true⟩ ∧ 0 < p.generation) ∧
        p.sourceReady = true ∧ p.verifyLocalCopy = true ∧
        a.stampId = p.authority ∧ a.dedicatedTenant = none ∧
        eligibleIdentities ≠ [] ∧ ∀ eligible ∈ eligibleIdentities, eligible = true := by
  cases plan <;> cases authority <;>
    simp [admitsPublication, admitted_generation, List.all_eq_true, and_assoc]

theorem publication_selects_exactly_planned_tenant :
    selectsTenantRow plannedTenant rowTenant = true ↔ rowTenant = plannedTenant := by
  simp [selectsTenantRow]

end Publication

namespace AuditSequence

/-- Retained IDs below zero do not contribute to the lower bound of a positive sequence. -/
def restartValue (compatible called : Bool) (retained lastValue limit : Nat) : Option Nat :=
  let next := max (retained + 1) (lastValue + called.toNat)
  if compatible && decide (next ≤ limit) then some next else none

theorem restart_value_iff :
    restartValue compatible called retained lastValue limit = some next ↔
      compatible = true ∧ next = max (retained + 1) (lastValue + called.toNat) ∧ next ≤ limit := by
  unfold restartValue
  dsimp only
  constructor
  · intro result
    split at result
    · rename_i admitted
      simp only [Bool.and_eq_true, decide_eq_true_eq] at admitted
      cases Option.some.inj result
      exact ⟨admitted.1, rfl, admitted.2⟩
    · contradiction
  · rintro ⟨rfl, rfl, bounded⟩
    simp [bounded]

theorem restart_value_avoids_reuse
    (accepted : restartValue compatible called retained lastValue limit = some next) :
    retained < next ∧ lastValue + called.toNat ≤ next := by
  obtain ⟨_, rfl, _⟩ := restart_value_iff.mp accepted
  exact ⟨Nat.lt_of_succ_le (Nat.le_max_left ..), Nat.le_max_right ..⟩

end AuditSequence

end StaffMatchingSpec.StampGeneration
