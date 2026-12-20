import StaffMatchingSpec.AnalyticsCohort
import Lean.Data.Json

namespace AnalyticsCohortOracle

open StaffMatchingSpec.AnalyticsCohort
open Lean (Json toJson)

private def opA : OperatorKey := ("tenant-one", "operator-a")
private def opB : OperatorKey := ("tenant-one", "operator-b")
private def foreignA : OperatorKey := ("tenant-two", "operator-a")
private def foreignC : OperatorKey := ("tenant-two", "operator-c")
private def orphan : OperatorKey := ("tenant-one", "operator-c")

private def ctx : Context :=
  ⟨opA.1, [opA, opB, foreignA, foreignC, opA], some [opA, foreignA, foreignC]⟩

private def staff (n : Nat) : Option String := some ("staff-" ++ toString n)

private def placement (op : OperatorKey) (n : Nat) : Placement :=
  ⟨op, staff n, some (Int.ofNat (n % 2)), some (Int.ofNat (n * 3)), some (Int.ofNat (n * 45))⟩

private def noise : List Placement := [
  placement opB 20, placement opB 21, placement orphan 22, placement foreignA 23, placement foreignC 24,
  { placement opA 25 with staffId := none },
  { placement opA 26 with staffId := some "" },
  { placement opA 27 with retained := none, commuteMinutes := none, overtimeMinutes := none }
]

private def cohort (op : OperatorKey) (count : Nat) : List Placement :=
  (List.range count).map (placement op)

private def duplicates : List Placement := [
  ⟨opA, staff 0, some 1, some 42, some 900⟩,
  ⟨opA, staff 0, some 1, some 27, some 450⟩,
  ⟨opA, staff 0, some 0, some 12, some 0⟩
]

private def boundaryCases : List (String × Context × List Placement) :=
  (List.range 8).flatMap fun count =>
    let rows := cohort opA count
    let suffix := "-" ++ toString count
    [("distinct" ++ suffix, ctx, rows),
      ("with-out-of-scope-and-blank-rows" ++ suffix, ctx, rows ++ noise),
      ("with-duplicate-staff" ++ suffix, ctx, if count = 0 then rows else rows ++ duplicates),
      ("mixed" ++ suffix, ctx, rows ++ noise ++ (if count = 0 then [] else duplicates))]

private def cases : List (String × Context × List Placement) :=
  let zeroRows := (cohort opA 5).map fun row =>
    { row with retained := some 0, commuteMinutes := some 0, overtimeMinutes := some 0 }
  let noRetention := { placement opA 4 with retained := none }
  let invalidRetention := { placement opA 5 with retained := some 2, commuteMinutes := none }
  let invalidNegativeRetention :=
    { placement opA 6 with retained := some (-1), commuteMinutes := none, overtimeMinutes := none }
  let missingOvertime := { placement opA 7 with overtimeMinutes := none }
  boundaryCases ++ [
    ("zero-is-observed", ctx, zeroRows),
    ("some-metrics-blank", ctx, cohort opA 4 ++ [noRetention, invalidRetention, invalidNegativeRetention]),
    ("overtime-blank-only", ctx, cohort opA 4 ++ [missingOvertime]),
    ("observed-duplicate-and-unobserved-new-id", ctx, cohort opA 4 ++
      [{ placement opA 4 with retained := none }, placement opA 1]),
    ("tenant-baseline-visible-operator-blank", ctx, cohort opA 4 ++ [placement opB 5, placement opB 6]),
    ("tenant-and-operator-zero-delta", ctx, zeroRows ++ [{ placement opB 9 with retained := some 0 }]),
    ("same-staff-in-two-operators", { ctx with selectedPairs := some [opA, opB] },
      cohort opA 4 ++ cohort opB 4),
    ("all-dimension-operators", { ctx with selectedPairs := none }, cohort opA 4 ++ noise),
    ("empty-selection", { ctx with selectedPairs := some [] }, cohort opA 7 ++ noise),
    ("empty-dimension", { ctx with dimension := [] }, cohort opA 7 ++ noise),
    ("other-tenant-selection", { ctx with selectedPairs := some [foreignA] }, cohort opA 7 ++ noise),
    ("absent-dimension-pair", { ctx with selectedPairs := some [orphan] }, cohort orphan 7 ++ noise),
    ("other-tenant-data-only", ctx, cohort foreignA 7 ++ cohort foreignC 7),
    ("other-tenant-with-its-own-scope", { ctx with tenantId := foreignA.1 },
      cohort foreignA 7 ++ cohort foreignC 4 ++ noise)
  ]

private def keyJson (key : OperatorKey) : Json :=
  Json.mkObj [("tenant_id", toJson key.1), ("operator_id", toJson key.2)]

private def placementJson (row : Placement) : Json :=
  Json.mkObj [("tenant_id", toJson row.operatorKey.1), ("operator_id", toJson row.operatorKey.2),
    ("staff_id", toJson row.staffId), ("retained_180d", toJson row.retained),
    ("actual_commute_minutes", toJson row.commuteMinutes),
    ("actual_monthly_overtime_min", toJson row.overtimeMinutes)]

private def amountJson : Option Amount → Json
  | none => Json.null
  | some value => Json.mkObj [("numerator", toJson value.numerator), ("denominator", toJson value.denominator)]

private def caseJson (name : String) (context : Context) (rows : List Placement) : Json :=
  let run metric := amountJson (guardedAggregate metric context.tenantId (operatorScope context) rows)
  Json.mkObj [
    ("name", toJson name), ("tenant_id", toJson context.tenantId),
    ("dimension", toJson (context.dimension.map keyJson)),
    ("selected_pairs", toJson (context.selectedPairs.map (List.map keyJson))),
    ("placements", toJson (rows.map placementJson)),
    ("expected", Json.mkObj [("Retention Rate 6M %", run .retention), ("Avg Commute Minutes", run .commute),
      ("36 Agreement Utilization %", run .overtime),
      ("Operator Retention Delta vs Tenant Avg", amountJson (retentionDelta context rows))])
  ]

def json : Json :=
  let projectionCases :=
    [["tenant_id", "operator_id", "retained_180d"], ["tenant_id", "actual_commute_minutes"]] ++
      prohibitedAnalyticsColumns.flatMap fun column => [[column], ["tenant_id", column.toUpper]]
  Json.mkObj [("schema_version", toJson (1 : Nat)), ("case_count", toJson cases.length),
    ("cases", toJson (cases.map fun (name, context, rows) => caseJson name context rows)),
    ("prohibited_columns", toJson prohibitedAnalyticsColumns),
    ("projection_cases", toJson (projectionCases.map fun columns =>
      Json.mkObj [("columns", toJson columns), ("allowed", toJson (analyticsProjectionAllowed columns))]))]

end AnalyticsCohortOracle
