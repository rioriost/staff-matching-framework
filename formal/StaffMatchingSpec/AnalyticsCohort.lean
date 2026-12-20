namespace StaffMatchingSpec.AnalyticsCohort

abbrev OperatorKey := String × String

inductive Metric where
  | retention | commute | overtime
  deriving DecidableEq

structure Placement where
  operatorKey : OperatorKey
  staffId : Option String
  retained : Option Int
  commuteMinutes : Option Int
  overtimeMinutes : Option Int

/-- The authenticated tenant and the dimension filter context. Fact filters already in force are
    represented by the input placements and are retained for both retention rates. -/
structure Context where
  tenantId : String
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

private def eligible (metric : Metric) (tenant : String) (operators : List OperatorKey)
    (row : Placement) : Bool :=
  row.operatorKey.1 == tenant && operators.contains row.operatorKey &&
    row.staffId.isSome && row.staffId != some "" && (observedValue metric row).isSome

def contributingRows (metric : Metric) (tenant : String) (operators : List OperatorKey)
    (rows : List Placement) : List Placement :=
  rows.filter (eligible metric tenant operators)

private def distinct : List String → List String
  | [] => []
  | staff :: rest => (distinct rest).insert staff

def contributingStaff (rows : List Placement) : List String :=
  distinct (rows.filterMap Placement.staffId)

def operatorScope (ctx : Context) : List OperatorKey :=
  ctx.dimension.filter fun key =>
    key.1 == ctx.tenantId && (ctx.selectedPairs.getD ctx.dimension).contains key

def tenantScope (ctx : Context) : List OperatorKey :=
  ctx.dimension.filter fun key =>
    key.1 == ctx.tenantId && (operatorScope ctx).any (fun selected => selected.1 == key.1)

def guardedAggregate (metric : Metric) (tenant : String) (operators : List OperatorKey)
    (rows : List Placement) : Option Amount :=
  let observed := contributingRows metric tenant operators rows
  if 5 ≤ (contributingStaff observed).length then
    let sum := (observed.filterMap (observedValue metric)).foldr (· + ·) 0
    some (match metric with
      | .retention => ⟨sum * 100, observed.length⟩
      | .commute => ⟨sum, observed.length⟩
      | .overtime => ⟨sum * 100, observed.length * 2700⟩)
  else none

def guardedDelta (op tenant : Option Amount) : Option Amount :=
  match op, tenant with
  | some a, some b =>
    some ⟨a.numerator * b.denominator - b.numerator * a.denominator,
      a.denominator * b.denominator⟩
  | _, _ => none

def retentionDelta (ctx : Context) (rows : List Placement) : Option Amount :=
  guardedDelta (guardedAggregate .retention ctx.tenantId (operatorScope ctx) rows)
    (guardedAggregate .retention ctx.tenantId (tenantScope ctx) rows)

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
      key ∈ ctx.dimension ∧ key.1 = ctx.tenantId ∧
        key ∈ ctx.selectedPairs.getD ctx.dimension := by
  simp [operatorScope, and_assoc]

theorem tenant_scope_iff (ctx : Context) (key : OperatorKey) :
    key ∈ tenantScope ctx ↔
      key ∈ ctx.dimension ∧ key.1 = ctx.tenantId ∧ operatorScope ctx ≠ [] := by
  simp only [tenantScope, List.mem_filter, Bool.and_eq_true, beq_iff_eq, List.any_eq_true, and_assoc]
  constructor
  · rintro ⟨hDim, hTenant, witness, hMem, _⟩
    exact ⟨hDim, hTenant, fun h => by simp [h] at hMem⟩
  · rintro ⟨hDim, hTenant, hNonempty⟩
    cases h : operatorScope ctx with
    | nil => exact False.elim (hNonempty h)
    | cons witness rest =>
      have hMem : witness ∈ operatorScope ctx := by simp [h]
      exact ⟨hDim, hTenant, witness, List.mem_cons_self ..,
        (operator_scope_iff ctx witness).mp hMem |>.2.1.trans hTenant.symm⟩

theorem contributing_rows_iff (metric : Metric) (tenant : String) (operators : List OperatorKey)
    (rows : List Placement) (row : Placement) :
    row ∈ contributingRows metric tenant operators rows ↔
      row ∈ rows ∧ row.operatorKey.1 = tenant ∧ row.operatorKey ∈ operators ∧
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

theorem guarded_aggregate_ignores_ineligible_row (metric : Metric) (tenant : String)
    (operators : List OperatorKey) (rows : List Placement) (row : Placement)
    (h : row.operatorKey.1 ≠ tenant ∨ row.operatorKey ∉ operators ∨
      row.staffId = none ∨ row.staffId = some "" ∨ observedValue metric row = none) :
    guardedAggregate metric tenant operators (row :: rows) =
      guardedAggregate metric tenant operators rows := by
  have hEligible : eligible metric tenant operators row = false := by
    rcases h with h | h | h | h | h <;> simp [eligible, h]
  simp [guardedAggregate, contributingRows, hEligible]

theorem guarded_aggregate_blank_iff (metric : Metric) (tenant : String)
    (operators : List OperatorKey) (rows : List Placement) :
    guardedAggregate metric tenant operators rows = none ↔
      (contributingStaff (contributingRows metric tenant operators rows)).length < 5 := by
  by_cases h : 5 ≤ (contributingStaff (contributingRows metric tenant operators rows)).length
  · cases metric <;> simp [guardedAggregate, h, Nat.not_lt.mpr h]
  · simp [guardedAggregate, h, Nat.lt_of_not_ge h]

theorem guarded_delta_blank_iff (op tenant : Option Amount) :
    guardedDelta op tenant = none ↔ op = none ∨ tenant = none := by
  cases op <;> cases tenant <;> simp [guardedDelta]

theorem retention_delta_suppressed_iff (ctx : Context) (rows : List Placement) :
    retentionDelta ctx rows = none ↔
      (contributingStaff (contributingRows .retention ctx.tenantId (operatorScope ctx) rows)).length < 5 ∨
      (contributingStaff (contributingRows .retention ctx.tenantId (tenantScope ctx) rows)).length < 5 := by
  simp only [retentionDelta, guarded_delta_blank_iff, guarded_aggregate_blank_iff]

end StaffMatchingSpec.AnalyticsCohort
