import StaffMatchingSpec.AnalyticsCohort
import Lean.Data.Json

namespace AnalyticsCohortOracle

open StaffMatchingSpec.AnalyticsCohort
open Lean (Json toJson)

private def tenantA := "00000000-0000-0000-0000-000000000011"
private def tenantB := "00000000-0000-0000-0000-000000000022"
private def branchA := "00000000-0000-0000-0000-000000000033"
private def branchB := "00000000-0000-0000-0000-000000000044"
private def opA : OperatorKey := (tenantA, branchA, "operator-a")
private def opB : OperatorKey := (tenantA, branchA, "operator-b")
private def siblingA : OperatorKey := (tenantA, branchB, "operator-a")
private def foreignA : OperatorKey := (tenantB, branchA, "operator-a")
private def foreignC : OperatorKey := (tenantB, branchA, "operator-c")
private def orphan : OperatorKey := (tenantA, branchA, "operator-c")

private def ctx : Context :=
  ⟨tenantA, some branchA, [opA, opB, siblingA, foreignA, foreignC, opA], some [opA, siblingA, foreignA, foreignC]⟩

private def staff (n : Nat) : Option String := some ("staff-" ++ toString n)

private def placement (op : OperatorKey) (n : Nat) : Placement :=
  ⟨op, staff n, some (Int.ofNat (n % 2)), some (Int.ofNat (n * 3)), some (Int.ofNat (n * 45))⟩

private def noise : List Placement := [
  placement opB 20, placement opB 21, placement orphan 22, placement foreignA 23, placement foreignC 24,
  placement siblingA 33, placement siblingA 34,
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
    ("branch-baseline-visible-operator-blank", ctx, cohort opA 4 ++ [placement opB 5, placement opB 6]),
    ("branch-and-operator-zero-delta", ctx, zeroRows ++ [{ placement opB 9 with retained := some 0 }]),
    ("same-staff-in-two-operators", { ctx with selectedPairs := some [opA, opB] },
      cohort opA 4 ++ cohort opB 4),
    ("all-dimension-operators", { ctx with selectedPairs := none }, cohort opA 4 ++ noise),
    ("empty-selection", { ctx with selectedPairs := some [] }, cohort opA 7 ++ noise),
    ("empty-dimension", { ctx with dimension := [] }, cohort opA 7 ++ noise),
    ("other-tenant-selection", { ctx with selectedPairs := some [foreignA] }, cohort opA 7 ++ noise),
    ("other-tenant-selection-with-five", { ctx with selectedPairs := some [foreignA] },
      cohort opA 7 ++ cohort foreignA 5),
    ("absent-dimension-pair", { ctx with selectedPairs := some [orphan] }, cohort orphan 7 ++ noise),
    ("other-tenant-data-only", ctx, cohort foreignA 7 ++ cohort foreignC 7),
    ("other-tenant-with-its-own-scope", { ctx with tenantId := tenantB },
      cohort foreignA 7 ++ cohort foreignC 4 ++ noise),
    ("sibling-branch-cannot-raise-five", ctx, cohort opA 4 ++ [placement siblingA 5]),
    ("sibling-branch-cannot-change-released-baseline", ctx,
      zeroRows ++ cohort opB 5 ++ [placement siblingA 55, placement siblingA 57, placement foreignA 59]),
    ("sibling-branch-selected", { ctx with selectedPairs := some [siblingA] }, cohort opA 7 ++ cohort siblingA 7),
    ("sibling-branch-with-its-own-scope", { ctx with branchId := some branchB }, cohort opA 7 ++ cohort siblingA 5),
    ("no-branch", { ctx with branchId := none }, cohort opA 7 ++ cohort siblingA 7),
    ("short-branch-does-not-authorize-matching-source-row",
      { ctx with branchId := some "short", dimension := [(tenantA, "short", "operator-a")], selectedPairs := none },
      cohort (tenantA, "short", "operator-a") 7)
  ]

private def keyJson (key : OperatorKey) : Json :=
  Json.mkObj [("tenant_id", toJson key.1), ("branch_id", toJson key.2.1), ("operator_id", toJson key.2.2)]

private def placementJson (row : Placement) : Json :=
  Json.mkObj [("tenant_id", toJson row.operatorKey.1), ("branch_id", toJson row.operatorKey.2.1),
    ("operator_id", toJson row.operatorKey.2.2),
    ("staff_id", toJson row.staffId), ("retained_180d", toJson row.retained),
    ("actual_commute_minutes", toJson row.commuteMinutes),
    ("actual_monthly_overtime_min", toJson row.overtimeMinutes)]

private def amountJson : Option Amount → Json
  | none => Json.null
  | some value => Json.mkObj [("numerator", toJson value.numerator), ("denominator", toJson value.denominator)]

private def caseJson (name : String) (context : Context) (rows : List Placement) : Json :=
  let run metric := amountJson (guardedAggregate metric context (operatorScope context) rows)
  Json.mkObj [
    ("name", toJson name), ("tenant_id", toJson context.tenantId), ("branch_id", toJson context.branchId),
    ("dimension", toJson (context.dimension.map keyJson)),
    ("selected_pairs", toJson (context.selectedPairs.map (List.map keyJson))),
    ("placements", toJson (rows.map placementJson)),
    ("expected", Json.mkObj [("Retention Rate 6M %", run .retention), ("Avg Commute Minutes", run .commute),
      ("36 Agreement Utilization %", run .overtime),
      ("Operator Retention Delta vs Branch Avg", amountJson (retentionDelta context rows))])
  ]

private def unitFields (unit : OneLakeScanUnit) : List (String × Json) :=
  [("tableId", toJson unit.tableId), ("deltaVersion", toJson unit.deltaVersion),
    ("schemaSha256", toJson unit.schemaSha256), ("partitionSha256", toJson unit.partitionSha256),
    ("rows", toJson unit.rows)]

private def resultJson (result : OneLakeScanResult) : Json :=
  let categories := if result.unit.partitionSha256.isSome then
    ["names", "phoneNumbers", "emailAddresses", "streetAddresses"]
    else ["vaultDerivedColumns", "prohibitedColumns"]
  Json.mkObj (unitFields result.unit ++ [("complete", toJson result.complete),
    ("findings", Json.mkObj (categories.zipWith (fun key count => (key, toJson count))
      (result.findings :: List.replicate (categories.length - 1) 0)))])

private def scanCases : List Json :=
  let hash (c : Char) := String.mk (List.replicate 64 c)
  let schema : OneLakeScanUnit := ⟨"00000000-0000-0000-0000-000000000001", 7, hash 'a', none, 0⟩
  let first := { schema with partitionSha256 := some (hash '1'), rows := 42 }
  let second := { schema with partitionSha256 := some (hash '2'), rows := 9 }
  let empty := { schema with tableId := "00000000-0000-0000-0000-000000000002", deltaVersion := 0 }
  let extra := { schema with partitionSha256 := some (hash '3'), rows := 7 }
  let old := { first with deltaVersion := 6 }
  let changed := { first with schemaSha256 := hash 'b' }
  let inventory := [schema, first, second, empty]
  let good (unit : OneLakeScanUnit) : OneLakeScanResult := ⟨unit, true, 0⟩
  let clean (units : List OneLakeScanUnit) := units.map good
  let cases : List (String × List OneLakeScanUnit × List OneLakeScanResult) := [
    ("complete-in-any-order", inventory, clean inventory.reverse),
    ("empty-inventory", [], []),
    ("only-empty-tables", [empty], clean [empty]),
    ("only-empty-partitions", [schema, { first with rows := 0 }], clean [schema, { first with rows := 0 }]),
    ("omitted-schema-in-both", [first, second], clean [first, second]),
    ("duplicate-inventory-unit", first :: inventory, clean inventory),
    ("duplicate-scan-unit", inventory, good first :: clean inventory),
    ("unscanned-empty-schema", inventory, clean [schema, first, second]),
    ("unscanned-partition", inventory, clean [schema, first, empty]),
    ("unknown-partition", inventory, clean (extra :: inventory)),
    ("substituted-partition", inventory, clean [schema, first, extra, empty]),
    ("scanned-old-version", inventory, clean [schema, old, second, empty]),
    ("conflicting-inventory-versions", [schema, old, second], clean [schema, old, second]),
    ("scanned-wrong-schema", inventory, clean [schema, changed, second, empty]),
    ("scanned-fewer-rows", inventory, clean [schema, { first with rows := 41 }, second, empty]),
    ("incomplete-zero-finding", inventory, ⟨schema, false, 0⟩ :: clean [first, second, empty]),
    ("schema-finding", inventory, ⟨schema, true, 1⟩ :: clean [first, second, empty]),
    ("plain-text-finding", inventory, ⟨first, true, 1⟩ :: clean [schema, second, empty])
  ]
  cases.map fun (name, expected, actual) =>
    Json.mkObj [("name", toJson name), ("inventory", toJson (expected.map (Json.mkObj ∘ unitFields))),
      ("scan", toJson (actual.map resultJson)), ("accepted", toJson (oneLakeScanEvidenceAccepted expected actual))]

private def cohortRunChecks : List Json :=
  releaseCohortChecks.map fun c =>
    Json.mkObj [("id", toJson c.id), ("group", toJson c.group),
      ("dax", toJson c.dax), ("copilot", toJson c.copilot)]

private def cohortRunCases : List Json :=
  let required := releaseCohortChecks.map CohortRunCheck.id
  let observations := [required, required.reverse, [], required.drop 1, "unknown" :: required.drop 1,
    required.head! :: required.take (required.length - 1), "unknown" :: required]
  observations.map fun observed =>
    Json.mkObj [("ids", toJson observed), ("accepted", toJson (cohortRunCasesComplete observed))]

private def effect (factor : String) (treated control : Nat) : CausalEffect :=
  ⟨factor, causalEffectBp 800 treated control, causalSignificance 800 treated control⟩

private def effectJson (e : CausalEffect) : Json :=
  Json.mkObj [("factor", toJson e.factor), ("effectBp", toJson e.effectBp), ("significant", toJson e.significant)]

private def causalContrastCases : List Json :=
  let counts : List (Nat × Nat) :=
    [(0, 0), (800, 800), (400, 400), (401, 400), (400, 401), (423, 377), (424, 377), (424, 376), (376, 424)]
  counts.map fun (treated, control) => Json.mkObj [
    ("treated", toJson treated), ("control", toJson control), ("expected", effectJson (effect "commute_support" treated control))]

private def causalRunCases : List Json :=
  let commute := "commute_support"
  let schedule := "schedule_support"
  let reminder := "reminder"
  let fixtures : List (String × List CausalEffect × List String) :=
    [("commute-dominates", [effect commute 544 432, effect schedule 520 456, effect reminder 488 488], [commute, schedule]),
     ("schedule-dominates", [effect commute 392 456, effect schedule 480 368, effect reminder 424 424], [schedule, commute]),
     ("no-effect", [effect commute 400 400, effect schedule 400 400, effect reminder 400 400], [])]
  fixtures.map fun (id, expected, top) =>
    let first := expected.headD ⟨commute, 0, false⟩
    let observations := [(expected, top), (expected.reverse, top), (first :: expected.drop 2 ++ [first], top),
      (expected.drop 1, top), ({ first with effectBp := first.effectBp + 1 } :: expected.drop 1, top),
      ({ first with significant := !first.significant } :: expected.drop 1, top),
      (expected, if top.isEmpty then [commute, schedule] else top.reverse)]
    Json.mkObj [("id", toJson id), ("expected", toJson (expected.map effectJson)), ("top", toJson top),
      ("runs", toJson (observations.map fun (actual, ranking) => Json.mkObj [
        ("effects", toJson (actual.map effectJson)), ("topFactors", toJson ranking),
        ("accepted", toJson (causalResultMatches expected actual top ranking))]))]

private def causalCaseSets : List Json :=
  let ids := ["commute-dominates", "schedule-dominates", "no-effect"]
  [ids, ids.reverse, ids.drop 1, ids ++ ["no-effect"],
    ["commute-dominates", "schedule-dominates", "schedule-dominates"],
    ["commute-dominates", "schedule-dominates", "unknown"]].map fun observed =>
      Json.mkObj [("ids", toJson observed), ("accepted", toJson (causalRunCasesComplete observed))]

def json : Json :=
  let projectionCases :=
    [["tenant_id", "operator_id", "retained_180d"], ["tenant_id", "actual_commute_minutes"]] ++
      prohibitedAnalyticsColumns.flatMap fun column => [[column], ["tenant_id", column.toUpper]]
  Json.mkObj [("schema_version", toJson (2 : Nat)), ("case_count", toJson cases.length),
    ("cases", toJson (cases.map fun (name, context, rows) => caseJson name context rows)),
    ("prohibited_columns", toJson prohibitedAnalyticsColumns),
    ("projection_cases", toJson (projectionCases.map fun columns =>
      Json.mkObj [("columns", toJson columns), ("allowed", toJson (analyticsProjectionAllowed columns))])),
    ("onelake_scan_cases", toJson scanCases),
    ("cohort_run_checks", toJson cohortRunChecks),
    ("cohort_run_cases", toJson cohortRunCases),
    ("causal_contrast_cases", toJson causalContrastCases),
    ("causal_run_cases", toJson causalRunCases),
    ("causal_case_sets", toJson causalCaseSets)]

end AnalyticsCohortOracle
