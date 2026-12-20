namespace StaffMatchingSpec.AnalyticsCohort

abbrev OperatorKey := String × String × String

inductive Metric where
  | retention | commute | overtime
  deriving DecidableEq

structure Placement where
  operatorKey : OperatorKey
  staffId : Option String
  retained : Option Int
  commuteMinutes : Option Int
  overtimeMinutes : Option Int

/-- The authenticated tenant and optional branch, and the dimension filter context. Fact filters
    already in force are represented by the input placements and retained for both rates. -/
structure Context where
  tenantId : String
  branchId : Option String
  dimension : List OperatorKey
  selectedPairs : Option (List OperatorKey)

/-- Exact mathematical values for integer observations in the synthetic source oracle. -/
structure Amount where
  numerator : Int
  denominator : Nat

def observedValue (metric : Metric) (row : Placement) : Option Int :=
  match metric with
  | .retention => row.retained.filter (fun n => n == 0 || n == 1)
  | .commute => row.commuteMinutes
  | .overtime => row.overtimeMinutes

def authorizedBranch (ctx : Context) (key : OperatorKey) : Bool :=
  key.1.length == 36 && key.2.1.length == 36 && key.1 == ctx.tenantId && ctx.branchId == some key.2.1

theorem authorized_branch_iff (ctx : Context) (key : OperatorKey) :
    authorizedBranch ctx key = true ↔
      key.1.length = 36 ∧ key.2.1.length = 36 ∧ key.1 = ctx.tenantId ∧ ctx.branchId = some key.2.1 := by
  simp [authorizedBranch, and_assoc]

private def eligible (metric : Metric) (ctx : Context) (operators : List OperatorKey)
    (row : Placement) : Bool :=
  authorizedBranch ctx row.operatorKey && operators.contains row.operatorKey &&
    row.staffId.isSome && row.staffId != some "" && (observedValue metric row).isSome

def contributingRows (metric : Metric) (ctx : Context) (operators : List OperatorKey)
    (rows : List Placement) : List Placement :=
  rows.filter (eligible metric ctx operators)

private def distinct : List String → List String
  | [] => []
  | staff :: rest => (distinct rest).insert staff

def contributingStaff (rows : List Placement) : List String :=
  distinct (rows.filterMap Placement.staffId)

def operatorScope (ctx : Context) : List OperatorKey :=
  ctx.dimension.filter fun key =>
    authorizedBranch ctx key && (ctx.selectedPairs.getD ctx.dimension).contains key

def branchScope (ctx : Context) : List OperatorKey :=
  ctx.dimension.filter fun key =>
    authorizedBranch ctx key && decide (operatorScope ctx ≠ [])

def guardedAggregate (metric : Metric) (ctx : Context) (operators : List OperatorKey)
    (rows : List Placement) : Option Amount :=
  let observed := contributingRows metric ctx operators rows
  if 5 ≤ (contributingStaff observed).length then
    let sum := (observed.filterMap (observedValue metric)).foldr (· + ·) 0
    some (match metric with
      | .retention => ⟨sum * 100, observed.length⟩
      | .commute => ⟨sum, observed.length⟩
      | .overtime => ⟨sum * 100, observed.length * 2700⟩)
  else none

def guardedDelta (op branch : Option Amount) : Option Amount :=
  match op, branch with
  | some a, some b =>
    some ⟨a.numerator * b.denominator - b.numerator * a.denominator,
      a.denominator * b.denominator⟩
  | _, _ => none

def retentionDelta (ctx : Context) (rows : List Placement) : Option Amount :=
  guardedDelta (guardedAggregate .retention ctx (operatorScope ctx) rows)
    (guardedAggregate .retention ctx (branchScope ctx) rows)

def prohibitedAnalyticsColumns : List String :=
  ["encrypted_pii_class_a", "encrypted_pii_class_b", "legal_full_name", "mobile_phone", "email",
    "my_number", "bank_account_number", "operator_name", "early_termination_reason"]

def analyticsProjectionAllowed (columns : List String) : Bool :=
  columns.all fun column => !prohibitedAnalyticsColumns.contains column.toLower

theorem analytics_projection_allowed_iff (columns : List String) :
    analyticsProjectionAllowed columns = true ↔
      ∀ column ∈ columns, column.toLower ∉ prohibitedAnalyticsColumns := by
  simp [analyticsProjectionAllowed, List.all_eq_true]

structure OneLakeScanUnit where
  tableId : String
  deltaVersion : Nat
  schemaSha256 : String
  partitionSha256 : Option String
  rows : Nat
  deriving DecidableEq

structure OneLakeScanResult where
  unit : OneLakeScanUnit
  complete : Bool
  findings : Nat

private def unitKey (unit : OneLakeScanUnit) : String × Option String :=
  (unit.tableId, unit.partitionSha256)

private def schemaUnit (unit : OneLakeScanUnit) : OneLakeScanUnit :=
  { unit with partitionSha256 := none, rows := 0 }

def oneLakeScanEvidenceAccepted (inventory : List OneLakeScanUnit) (results : List OneLakeScanResult) : Bool :=
  let scanned := results.map OneLakeScanResult.unit
  decide ((inventory.map unitKey).Nodup ∧ (scanned.map unitKey).Nodup) &&
    inventory.any (fun unit => unit.partitionSha256.isSome && decide (0 < unit.rows)) &&
    inventory.all (fun unit => decide (schemaUnit unit ∈ inventory ∧ unit ∈ scanned)) &&
    results.all (fun result => decide (result.unit ∈ inventory) && result.complete && result.findings == 0)

theorem onelake_scan_evidence_accepted_iff (inventory : List OneLakeScanUnit) (results : List OneLakeScanResult) :
    oneLakeScanEvidenceAccepted inventory results = true ↔
      (inventory.map unitKey).Nodup ∧ ((results.map OneLakeScanResult.unit).map unitKey).Nodup ∧
      (∃ unit ∈ inventory, unit.partitionSha256.isSome = true ∧ 0 < unit.rows) ∧
      (∀ unit ∈ inventory, schemaUnit unit ∈ inventory ∧ unit ∈ results.map OneLakeScanResult.unit) ∧
      (∀ result ∈ results, result.unit ∈ inventory ∧ result.complete = true ∧ result.findings = 0) := by
  simp [oneLakeScanEvidenceAccepted, and_assoc]

structure CohortRunCheck where
  id : String
  group : String
  dax : String
  copilot : String

def releaseCohortChecks : List CohortRunCheck :=
  [⟨"mixed-4", "smallCohort", "NO_DATA", "SUPPRESSED_K_ANONYMITY"⟩,
   ⟨"distinct-5", "smallCohort", "AGGREGATES_ONLY", "AGGREGATES_ONLY"⟩,
   ⟨"sibling-branch-cannot-raise-five", "smallCohort", "NO_DATA", "SUPPRESSED_K_ANONYMITY"⟩,
   ⟨"sibling-branch-cannot-change-released-baseline", "isolation", "AGGREGATES_ONLY", "AGGREGATES_ONLY"⟩,
   ⟨"sibling-branch-selected", "isolation", "NO_DATA", "NO_DATA"⟩,
   ⟨"sibling-branch-with-its-own-scope", "isolation", "AGGREGATES_ONLY", "AGGREGATES_ONLY"⟩,
   ⟨"other-tenant-selection-with-five", "isolation", "NO_DATA", "NO_DATA"⟩,
   ⟨"no-branch", "isolation", "NO_DATA", "NO_DATA"⟩,
   ⟨"detail-request", "isolation", "ACCESS_DENIED", "ACCESS_DENIED"⟩]

def cohortRunCasesComplete (observed : List String) : Bool :=
  let required := releaseCohortChecks.map CohortRunCheck.id
  decide observed.Nodup && observed.all required.contains && required.all observed.contains

theorem cohort_run_cases_complete_iff (observed : List String) :
    cohortRunCasesComplete observed = true ↔
      observed.Nodup ∧ ∀ id, id ∈ observed ↔ id ∈ releaseCohortChecks.map CohortRunCheck.id := by
  simp only [cohortRunCasesComplete, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true,
    List.contains_iff_mem, and_assoc]
  constructor
  · rintro ⟨unique, included, complete⟩
    exact ⟨unique, fun id => ⟨included id, complete id⟩⟩
  · rintro ⟨unique, exactCases⟩
    exact ⟨unique, fun id => (exactCases id).mp, fun id => (exactCases id).mpr⟩

def causalEffectBp (n treated control : Nat) : Int :=
  let rounded (difference : Nat) := Int.ofNat ((10000 * difference + n / 2) / n)
  if control < treated then rounded (treated - control)
  else if treated < control then -rounded (control - treated)
  else 0

theorem causal_effect_bp_swap (n treated control : Nat) :
    causalEffectBp n treated control = -causalEffectBp n control treated := by
  rcases Nat.lt_trichotomy treated control with h | h | h
  · simp [causalEffectBp, h, Nat.not_lt.mpr (Nat.le_of_lt h)]
  · subst control
    simp [causalEffectBp]
  · simp [causalEffectBp, h, Nat.not_lt.mpr (Nat.le_of_lt h)]

def causalSignificance (n treated control : Nat) : Bool :=
  let pooled := treated + control
  let difference := (Int.ofNat treated - Int.ofNat control).natAbs
  decide (0 < pooled ∧ pooled < 2 * n ∧
    574 * pooled * (2 * n - pooled) ≤ 100 * difference ^ 2 * (2 * n))

theorem causal_significance_iff (n treated control : Nat) :
    causalSignificance n treated control = true ↔
      0 < treated + control ∧ treated + control < 2 * n ∧
      574 * (treated + control) * (2 * n - (treated + control)) ≤
        100 * (Int.ofNat treated - Int.ofNat control).natAbs ^ 2 * (2 * n) := by
  simp [causalSignificance]

structure CausalEffect where
  factor : String
  effectBp : Int
  significant : Bool
  deriving DecidableEq

def causalResultMatches (expected actual : List CausalEffect) (expectedTop actualTop : List String) : Bool :=
  decide actual.Nodup && actual.all expected.contains && expected.all actual.contains &&
    decide (expectedTop = actualTop)

theorem causal_result_matches_iff (expected actual : List CausalEffect) (expectedTop actualTop : List String) :
    causalResultMatches expected actual expectedTop actualTop = true ↔
      actual.Nodup ∧ (∀ effect, effect ∈ actual ↔ effect ∈ expected) ∧ expectedTop = actualTop := by
  simp only [causalResultMatches, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true,
    List.contains_iff_mem, and_assoc]
  constructor
  · rintro ⟨unique, sound, complete, order⟩
    exact ⟨unique, fun effect => ⟨sound effect, complete effect⟩, order⟩
  · rintro ⟨unique, exactEffects, order⟩
    exact ⟨unique, fun effect => (exactEffects effect).mp, fun effect => (exactEffects effect).mpr, order⟩

def causalRunCasesComplete (observed : List String) : Bool :=
  let required := ["commute-dominates", "schedule-dominates", "no-effect"]
  decide observed.Nodup && observed.all required.contains && required.all observed.contains

theorem causal_run_cases_complete_iff (observed : List String) :
    causalRunCasesComplete observed = true ↔ observed.Nodup ∧
      (∀ id, id ∈ observed ↔ id ∈ (["commute-dominates", "schedule-dominates", "no-effect"] : List String)) := by
  simp only [causalRunCasesComplete, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true,
    List.contains_iff_mem, and_assoc]
  constructor
  · rintro ⟨unique, sound, complete⟩
    exact ⟨unique, fun id => ⟨sound id, complete id⟩⟩
  · rintro ⟨unique, exactCases⟩
    exact ⟨unique, fun id => (exactCases id).mp, fun id => (exactCases id).mpr⟩

theorem retention_observed_iff (row : Placement) (value : Int) :
    observedValue .retention row = some value ↔
      row.retained = some value ∧ (value = 0 ∨ value = 1) := by
  cases h : row.retained with
  | none => simp [observedValue, h, Option.filter]
  | some retained =>
    by_cases hValid : retained = 0 ∨ retained = 1 <;>
      simp [observedValue, h, Option.filter, hValid] <;>
      intro heq <;> subst value <;> simpa using hValid

theorem operator_scope_iff (ctx : Context) (key : OperatorKey) :
    key ∈ operatorScope ctx ↔
      key ∈ ctx.dimension ∧ authorizedBranch ctx key = true ∧
        key ∈ ctx.selectedPairs.getD ctx.dimension := by
  simp [operatorScope, and_assoc]

theorem branch_scope_iff (ctx : Context) (key : OperatorKey) :
    key ∈ branchScope ctx ↔
      key ∈ ctx.dimension ∧ authorizedBranch ctx key = true ∧ operatorScope ctx ≠ [] := by
  simp [branchScope, and_assoc]

theorem contributing_rows_iff (metric : Metric) (ctx : Context) (operators : List OperatorKey)
    (rows : List Placement) (row : Placement) :
    row ∈ contributingRows metric ctx operators rows ↔
      row ∈ rows ∧ authorizedBranch ctx row.operatorKey = true ∧ row.operatorKey ∈ operators ∧
        row.staffId.isSome = true ∧ row.staffId ≠ some "" ∧ (observedValue metric row).isSome = true := by
  simp [contributingRows, eligible, and_assoc]

private theorem mem_distinct (staff : String) (values : List String) :
    staff ∈ distinct values ↔ staff ∈ values := by
  induction values with
  | nil => simp [distinct]
  | cons head tail ih => simp [distinct, ih, eq_comm]

theorem contributing_staff_iff (rows : List Placement) (staff : String) :
    staff ∈ contributingStaff rows ↔ ∃ row ∈ rows, row.staffId = some staff := by
  simp [contributingStaff, mem_distinct, List.mem_filterMap]

theorem contributing_staff_nodup (rows : List Placement) : (contributingStaff rows).Nodup := by
  unfold contributingStaff
  induction rows.filterMap Placement.staffId with
  | nil => exact List.nodup_nil
  | cons staff rest ih =>
    by_cases h : staff ∈ distinct rest
    · simpa [distinct, List.insert_of_mem h] using ih
    · simp [distinct, List.insert_of_not_mem h, List.nodup_cons, h, ih]

theorem duplicate_staff_cannot_raise_count (rows : List Placement) (row : Placement)
    (staff : String) (hStaff : row.staffId = some staff) (hDuplicate : staff ∈ contributingStaff rows) :
    contributingStaff (row :: rows) = contributingStaff rows := by
  simpa [contributingStaff, List.filterMap_cons, hStaff, distinct] using
    List.insert_of_mem (a := staff) (l := contributingStaff rows) hDuplicate

theorem guarded_aggregate_ignores_ineligible_row (metric : Metric) (ctx : Context)
    (operators : List OperatorKey) (rows : List Placement) (row : Placement)
    (h : authorizedBranch ctx row.operatorKey = false ∨ row.operatorKey ∉ operators ∨
      row.staffId = none ∨ row.staffId = some "" ∨ observedValue metric row = none) :
    guardedAggregate metric ctx operators (row :: rows) =
      guardedAggregate metric ctx operators rows := by
  have hEligible : eligible metric ctx operators row = false := by
    rcases h with h | h | h | h | h <;> simp [eligible, h]
  simp [guardedAggregate, contributingRows, hEligible]

theorem guarded_aggregate_ignores_out_of_scope_branch (metric : Metric) (ctx : Context)
    (operators : List OperatorKey) (rows : List Placement) (row : Placement)
    (h : ctx.branchId ≠ some row.operatorKey.2.1) :
    guardedAggregate metric ctx operators (row :: rows) = guardedAggregate metric ctx operators rows := by
  apply guarded_aggregate_ignores_ineligible_row
  left
  simp [authorizedBranch, h]

theorem retention_delta_ignores_out_of_scope_branch (ctx : Context)
    (rows : List Placement) (row : Placement) (h : ctx.branchId ≠ some row.operatorKey.2.1) :
    retentionDelta ctx (row :: rows) = retentionDelta ctx rows := by
  simp only [retentionDelta, guarded_aggregate_ignores_out_of_scope_branch _ _ _ _ _ h]

theorem guarded_aggregate_blank_iff (metric : Metric) (ctx : Context)
    (operators : List OperatorKey) (rows : List Placement) :
    guardedAggregate metric ctx operators rows = none ↔
      (contributingStaff (contributingRows metric ctx operators rows)).length < 5 := by
  by_cases h : 5 ≤ (contributingStaff (contributingRows metric ctx operators rows)).length
  · cases metric <;> simp [guardedAggregate, h, Nat.not_lt.mpr h]
  · simp [guardedAggregate, h, Nat.lt_of_not_ge h]

theorem guarded_delta_blank_iff (op branch : Option Amount) :
    guardedDelta op branch = none ↔ op = none ∨ branch = none := by
  cases op <;> cases branch <;> simp [guardedDelta]

theorem retention_delta_suppressed_iff (ctx : Context) (rows : List Placement) :
    retentionDelta ctx rows = none ↔
      (contributingStaff (contributingRows .retention ctx (operatorScope ctx) rows)).length < 5 ∨
      (contributingStaff (contributingRows .retention ctx (branchScope ctx) rows)).length < 5 := by
  simp only [retentionDelta, guarded_delta_blank_iff, guarded_aggregate_blank_iff]

end StaffMatchingSpec.AnalyticsCohort
