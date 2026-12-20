import StaffMatchingSpec
import Lean.Data.Json
import PiiAuthorizationOracle
import FeedbackNoteOracle
import WasmAdmissionOracle
import GovernanceTagOracle
import AnalyticsCohortOracle
import AuditChainOracle
import MatchingFeatureScoreOracle
import StampGenerationOracle
import AllocationCertificateOracle
import RecoveryReconciliationOracle
import ReleaseAdmissionOracle

open StaffMatchingSpec

def roleToString : TenantRole → String
  | TenantRole.Operator => "Operator"
  | TenantRole.BranchManager => "BranchManager"
  | TenantRole.ComplianceOfficer => "ComplianceOfficer"
  | TenantRole.SecurityAdmin => "SecurityAdmin"
  | TenantRole.Viewer => "Viewer"

def modeToString : IsolationMode → String
  | IsolationMode.SharedPoolRls => "SharedPoolRls"
  | IsolationMode.DeploymentStamp => "DeploymentStamp"

def boolJson (b : Bool) : String :=
  if b then "true" else "false"

private def piiQuotaRow (caseId : Nat) (role : TenantRole) (used15m used24h : Nat) : String :=
  let remaining := (piiRevealQuotaAfter used15m used24h).map toString |>.getD "null"
  s!"    \{\"case_id\": {caseId}, \"role\": \"{roleToString role}\", \"used_15m\": {used15m}, \"used_24h\": {used24h}, \"expected_remaining_15m_quota\": {remaining}}"

private def piiQuotaCases : List (TenantRole × Nat × Nat) :=
  [TenantRole.Operator, TenantRole.BranchManager, TenantRole.ComplianceOfficer].flatMap fun role =>
    [0, 7, 13, 14, 15, 16].flatMap fun used15m =>
      [58, 59, 60, 61].map fun used24h => (role, used15m, used24h)

private def laborMinWage : Nat := 1163

private def laborCase (endDay orgDay indDay : Nat) (wage : Nat := laborMinWage)
    (rest : Nat := 11) (indef : Bool := false) : DispatchComplianceInput := {
  dispatchEndDay := endDay
  orgUnitConflictDay := orgDay
  individualConflictDay := indDay
  isIndefiniteEmployment := indef
  offeredWageYen := wage
  regionalMinWageYen := laborMinWage
  restHoursBeforeShift := rest
}

private def neighboringDays (day : Nat) : List Nat := [day + 1, day, day - 1]

private def laborBoundaryCases (endDay : Nat) (indDays : List Nat) (indef : Bool := false) :
    List DispatchComplianceInput :=
  (neighboringDays endDay).flatMap fun orgDay =>
    indDays.flatMap fun indDay =>
      [laborMinWage - 1, laborMinWage, laborMinWage + 1].flatMap fun wage =>
        [10, 11, 12].map fun rest => laborCase endDay orgDay indDay wage rest indef

private def laborCalendarCases (endDay : Nat) : List DispatchComplianceInput := [
  laborCase endDay (endDay + 1) (endDay + 1),
  laborCase endDay endDay (endDay + 1),
  laborCase endDay (endDay + 1) endDay
]

private def laborCases : List DispatchComplianceInput :=
  let endDay := 1094
  laborBoundaryCases endDay (neighboringDays endDay) ++
  -- With the SQL start of 2027-12-02, these end on New Year's Day (31 days) and leap day.
  laborCalendarCases 30 ++ laborCalendarCases 89 ++
  [
    laborCase 365 1095 1095 1450 14,
    laborCase 365 1095 1095 1120 14,
    laborCase 365 1095 1095 1450 9,
    laborCase 1200 1095 1201 1450 14,
    laborCase 1200 1201 1095 1450 14
  ] ++
  -- Exercise the remaining gates after the individual cutoff, then add before/equal controls.
  laborBoundaryCases endDay [endDay - 1] true ++ [
    laborCase endDay (endDay + 1) (endDay + 1) (indef := true),
    laborCase endDay (endDay + 1) endDay (indef := true)
  ]

private def laborRow (caseId : Nat) (inp : DispatchComplianceInput) : String :=
  s!"    \{\"case_id\": {caseId}, \"dispatch_end_day\": {inp.dispatchEndDay}, \"org_conflict_day\": {inp.orgUnitConflictDay}, \"ind_conflict_day\": {inp.individualConflictDay}, \"is_indefinite\": {boolJson inp.isIndefiniteEmployment}, \"offered_wage\": {inp.offeredWageYen}, \"min_wage\": {inp.regionalMinWageYen}, \"rest_hours\": {inp.restHoursBeforeShift}, \"expected_feasible\": {boolJson (isLegallyFeasibleEdge inp)}}"

private def verdictToString : FeedbackVerdict → String
  | .accept => "ACCEPT"
  | .modify => "MODIFY"
  | .reject => "REJECT"

private def rotateToAxis [Inhabited α] (axis : Nat) (xs : Array α) : Array α :=
  xs.mapIdx fun i _ => xs[(i + xs.size - axis) % xs.size]!

private def normalizedFeedbackResult (axis : Nat) (verdict : FeedbackVerdict) (step : Nat)
    (weights features : Array Nat) : Array Nat × (Int × Int) × (Int × Int) × String := Id.run do
  let before := weights[axis]!
  let after := updateWeightBp before verdict step
  let feature := features[axis]!
  let mut otherWeight := 0
  let mut otherWeightedFeatures := 0
  for i in [:weights.size] do
    if i != axis then
      otherWeight := otherWeight + weights[i]!
      otherWeightedFeatures := otherWeightedFeatures + weights[i]! * features[i]!
  let beforeScore := normalizedScoreParts before feature otherWeight otherWeightedFeatures
  let afterScore := normalizedScoreParts after feature otherWeight otherWeightedFeatures
  let direction := match compare (normalizedScoreCrossDelta before after feature otherWeight otherWeightedFeatures) 0 with
    | .lt => "lower"
    | .eq => "equal"
    | .gt => "higher"
  return (weights.set! axis after, beforeScore, afterScore, direction)

private def normalizedFeedbackRow (caseId axis : Nat) (verdict : FeedbackVerdict) (step : Nat)
    (weights features : Array Nat) : String :=
  let (updated, (beforeNum, beforeDen), (afterNum, afterDen), direction) :=
    normalizedFeedbackResult axis verdict step weights features
  s!"    \{\"case_id\": {caseId}, \"axis\": {axis}, \"verdict\": \"{verdictToString verdict}\", \"step_bp\": {step}, \"weights_bp\": {weights.toList}, \"features_bp\": {features.toList}, \"updated_weights_bp\": {updated.toList}, \"previous_score_bp_ratio\": [{beforeNum}, {beforeDen}], \"updated_score_bp_ratio\": [{afterNum}, {afterDen}], \"expected_score_direction\": \"{direction}\"}"

private def normalizedFeedbackCases : List (Nat × FeedbackVerdict × Nat × Array Nat × Array Nat) := [
  (0, .accept, 180, #[1500, 1500, 1500, 1500, 1500], #[2000, 8000, 8000, 8000, 8000]),
  (1, .accept, 181, #[500, 1500, 2500, 1000, 2000], #[10000, 6400, 4000, 4000, 8000]),
  (2, .modify, 181, #[2000, 800, 2900, 1200, 1000], #[3500, 2500, 8500, 6500, 4500]),
  (3, .reject, 181, #[2400, 1500, 1800, 1200, 800], #[9000, 1500, 6000, 2000, 8000]),
  (4, .reject, 181, #[2400, 1500, 1800, 1200, 800], #[9000, 1500, 6000, 2000, 8000]),
  -- The targeted feature equals the other axes' weighted mean; both scores are exactly 0.5 in f64.
  (2, .accept, 960, #[600, 600, 1440, 600, 600], #[0, 2500, 5000, 7500, 10000]),
  (0, .accept, 180, #[3000, 1500, 1500, 1500, 1500], #[8500, 4500, 4500, 4500, 4500]),
  (1, .modify, 181, #[1500, 500, 1500, 1500, 1500], #[4500, 8500, 4500, 4500, 4500]),
  (2, .reject, 181, #[1500, 1500, 500, 1500, 1500], #[4500, 4500, 8500, 4500, 4500]),
  (3, .accept, 200, #[1500, 1500, 1500, 2900, 1500], #[4500, 4500, 4500, 8500, 4500]),
  (4, .reject, 200, #[1500, 1500, 1500, 1500, 600], #[8500, 8500, 8500, 8500, 4500]),
  (0, .modify, 1, #[1500, 1500, 1500, 1500, 1500], #[8500, 4500, 4500, 4500, 4500])
]

private def legacyMain (stdout : Bool) : IO Unit := do
  let modes := [IsolationMode.SharedPoolRls, IsolationMode.DeploymentStamp]
  let roles := [
    TenantRole.Operator,
    TenantRole.BranchManager,
    TenantRole.ComplianceOfficer,
    TenantRole.SecurityAdmin,
    TenantRole.Viewer
  ]
  let tenants := [1, 2]
  let consents := [true, false]
  let jits := [true, false]
  let velocities := List.range 16

  let mut piiRows : List String := []
  let mut caseId : Nat := 0
  for mode in modes do
    -- Shared RLS ignores stamps, so emit only one representative stamp.
    let stamps := match mode with
      | IsolationMode.SharedPoolRls => [10]
      | IsolationMode.DeploymentStamp => [10, 20]
    for tPrincipal in tenants do
      for sPrincipal in stamps do
        for role in roles do
          for consent in consents do
            for jit in jits do
              for vel in velocities do
                let ctx : PrincipalContext := {
                  tenantId := tPrincipal,
                  stampId := sPrincipal,
                  role := role,
                  hasCandidateConsent := consent,
                  hasValidJitTicket := jit,
                  remainingVelocityTokens := vel
                }
                let res : StaffResource := {
                  resourceTenantId := 1,
                  resourceStampId := 10,
                  staffId := 5001
                }
                let isoOk := checkTenantIsolation mode ctx res
                let piiOk := canRevealPii mode ctx res
                let row := s!"    \{\"case_id\": {caseId}, \"mode\": \"{modeToString mode}\", \"principal_tenant\": {tPrincipal}, \"principal_stamp\": {sPrincipal}, \"resource_tenant\": 1, \"resource_stamp\": 10, \"role\": \"{roleToString role}\", \"consent\": {boolJson consent}, \"jit_ticket\": {boolJson jit}, \"velocity_tokens\": {vel}, \"expected_isolation_ok\": {boolJson isoOk}, \"expected_pii_reveal_ok\": {boolJson piiOk}}"
                piiRows := row :: piiRows
                caseId := caseId + 1

  let lCaseId := laborCases.length

  let mut learnRows : List String := []
  for w in [1000, 2500, 4000] do
    for eta in [100, 250] do
      for feat in [50, 80, 100] do
        let base := scoreWithWeight w feat
        let wPos := updateWeightPositive w eta feat
        let wNeg := updateWeightNegative w eta feat
        let sPos := scoreWithWeight wPos feat
        let sNeg := scoreWithWeight wNeg feat
        let row := s!"    \{\"w_bp\": {w}, \"eta_bp\": {eta}, \"feature_bp\": {feat}, \"base_score\": {base}, \"pos_weight_bp\": {wPos}, \"pos_score\": {sPos}, \"neg_weight_bp\": {wNeg}, \"neg_score\": {sNeg}}"
        learnRows := row :: learnRows

  let mut wasmRows : List String := []
  for delta in [-5000, -1501, -1500, -450, 0, 600, 1500, 1501, 8000] do
    let clamped := clampPluginDeltaBp delta
    let row := s!"    \{\"raw_delta_bp\": {delta}, \"expected_clamped_bp\": {clamped}}"
    wasmRows := row :: wasmRows

  let piiJoined := String.intercalate ",\n" piiRows.reverse
  let piiQuotaJoined := String.intercalate ",\n" (piiQuotaCases.enum.map
    (fun (index, role, used15m, used24h) => piiQuotaRow (caseId + index) role used15m used24h))
  let laborJoined := String.intercalate ",\n" (laborCases.enum.map (fun (caseId, inp) => laborRow caseId inp))
  let learnJoined := String.intercalate ",\n" learnRows.reverse
  let normalizedJoined := String.intercalate ",\n" (normalizedFeedbackCases.enum.map
    (fun (caseId, axis, verdict, step, weights, features) =>
      normalizedFeedbackRow caseId axis verdict step weights features))
  let wasmJoined := String.intercalate ",\n" wasmRows.reverse

  let jsonOut := s!"\{\n  \"generator\": \"Lean 4.15.0 StaffMatchingSpec OracleGen\",\n  \"theorems_verified\": [\n    \"cross_tenant_zero_leakage\",\n    \"cross_stamp_zero_leakage\",\n    \"pii_reveal_authorized\",\n    \"security_admin_cannot_reveal_pii\",\n    \"viewer_cannot_reveal_pii\",\n    \"zero_velocity_tokens_blocks_pii\",\n    \"pii_quota_allows_iff\",\n    \"labour_law_conflict_hard_constraint\",\n    \"individual_conflict_date_hard_constraint\",\n    \"minimum_wage_hard_constraint\",\n    \"feedback_monotone_shift_positive\",\n    \"feedback_monotone_shift_negative\",\n    \"normalized_single_axis_direction\",\n    \"normalized_single_axis_accept_can_lower_score\",\n    \"wasm_delta_bounded_clamp\"\n  ],\n  \"pii_vectors_count\": {caseId},\n  \"pii_quota_vectors_count\": {piiQuotaCases.length},\n  \"labor_vectors_count\": {lCaseId},\n  \"pii_vectors\": [\n{piiJoined}\n  ],\n  \"pii_quota_vectors\": [\n{piiQuotaJoined}\n  ],\n  \"labor_vectors\": [\n{laborJoined}\n  ],\n  \"learning_vectors\": [\n{learnJoined}\n  ],\n  \"normalized_learning_vectors\": [\n{normalizedJoined}\n  ],\n  \"wasm_clamp_vectors\": [\n{wasmJoined}\n  ]\n}\n"
  if stdout then
    IO.print jsonOut
  else
    IO.FS.writeFile "../contracts/lean-oracle-vectors.json" jsonOut
    IO.println s!"[OK] Lean 4 Oracle generated {caseId} PII, {piiQuotaCases.length} PII quota, {lCaseId} Labor Law and {normalizedFeedbackCases.length} normalized feedback vectors -> ../contracts/lean-oracle-vectors.json"

namespace BoundaryOracle

open Lean (Json toJson)

private def row (domain : String) (input expected : List (String × Json)) : Json :=
  Json.mkObj [("domain", toJson domain), ("input", Json.mkObj input), ("expected", Json.mkObj expected)]

private def pii : Array Json := Id.run do
  let mut rows := #[]
  let resource : StaffResource := ⟨1, 10, 5001⟩
  for mode in [IsolationMode.SharedPoolRls, .DeploymentStamp] do
    for tenant in [1, 2] do
      for stamp in [10, 20] do
        for role in [TenantRole.Operator, .BranchManager, .ComplianceOfficer, .SecurityAdmin, .Viewer] do
          for consent in [true, false] do
            for jit in [true, false] do
              for tokens in [0, 1, 2] do
                let ctx : PrincipalContext := ⟨tenant, stamp, role, consent, jit, tokens⟩
                rows := rows.push (row "pii_reveal"
                  [("mode", toJson (modeToString mode)), ("principal_tenant", toJson tenant),
                   ("principal_stamp", toJson stamp), ("resource_tenant", toJson resource.resourceTenantId),
                   ("resource_stamp", toJson resource.resourceStampId), ("role", toJson (roleToString role)),
                   ("consent", toJson consent), ("jit_ticket", toJson jit), ("velocity_tokens", toJson tokens)]
                  [("isolation_ok", toJson (checkTenantIsolation mode ctx resource)),
                   ("pii_reveal_ok", toJson (canRevealPii mode ctx resource))])
  return rows

private def quota : Array Json := Id.run do
  let mut rows := #[]
  for used15m in [0, 1, 7, 13, 14, 15, 16] do
    for used24h in [0, 1, 14, 15, 16, 30, 58, 59, 60, 61] do
      if used15m ≤ used24h then
        rows := rows.push (row "pii_quota"
          [("used_15m", toJson used15m), ("used_24h", toJson used24h)]
          [("remaining_15m_quota", toJson (piiRevealQuotaAfter used15m used24h))])
  return rows

private def labor : Array Json := Id.run do
  let mut rows := #[]
  for endDay in [1, 365, 1095] do
    for minWage in [900, 1163, 1500] do
      for orgDay in neighboringDays endDay do
        for indDay in neighboringDays endDay do
          for indef in [false, true] do
            for wage in [minWage - 1, minWage, minWage + 1] do
              for rest in [10, 11, 12] do
                let input : DispatchComplianceInput := ⟨endDay, orgDay, indDay, indef, wage, minWage, rest⟩
                rows := rows.push (row "labor_feasibility"
                  [("dispatch_end_day", toJson endDay), ("org_conflict_day", toJson orgDay),
                   ("ind_conflict_day", toJson indDay), ("is_indefinite", toJson indef),
                   ("offered_wage", toJson wage), ("min_wage", toJson minWage), ("rest_hours", toJson rest)]
                  [("feasible", toJson (isLegallyFeasibleEdge input))])
  return rows

private def feedbackWeights (verdict : FeedbackVerdict) (step : Nat) : List Nat :=
  let edge : Int := match verdict with
    | .accept => 3000 - (step : Int)
    | .modify => 500 + ((step / 2 : Nat) : Int)
    | .reject => 500 + (step : Int)
  let adjacent := ([edge - 1, edge, edge + 1].filter fun w => 500 ≤ w ∧ w ≤ 3000).map Int.toNat
  ([500, 501, 1500, 2999, 3000] ++ adjacent).eraseDups

private def feedback : Array Json := Id.run do
  let mut rows := #[]
  -- Unchanged axes have weighted mean 4000 but a different arithmetic mean.
  for feature in [4000, 3999, 4001, 0, 10000] do
    for step in [0, 1, 2, 3, 179, 180, 181, 199, 200, 201, 2499, 2500, 2501, 4999, 5000, 5001, 4294967295] do
      for verdict in [FeedbackVerdict.accept, .modify, .reject] do
        for current in feedbackWeights verdict step do
          for axis in [:5] do
            let weights := rotateToAxis axis #[current, 500, 1000, 2000, 3000]
            let features := rotateToAxis axis #[feature, 0, 1000, 5000, 5000]
            let (updated, beforeScore, afterScore, direction) :=
              normalizedFeedbackResult axis verdict step weights features
            rows := rows.push (row "normalized_feedback"
              [("axis", toJson axis), ("verdict", toJson (verdictToString verdict)), ("step_bp", toJson step),
               ("weights_bp", toJson weights), ("features_bp", toJson features)]
              [("updated_weights_bp", toJson updated), ("previous_score_bp_ratio", toJson beforeScore),
               ("updated_score_bp_ratio", toJson afterScore), ("score_direction", toJson direction)])
  return rows

private def wasm : Array Json :=
  let nearClamp := (List.range 11).flatMap fun offset =>
    let magnitude : Int := 1495 + (offset : Int)
    [-magnitude, magnitude]
  ([0, -1, 1, -2147483648, 2147483647] ++ nearClamp).toArray.map fun delta =>
    row "wasm_clamp" [("raw_delta_bp", toJson delta)]
      [("clamped_bp", toJson (clampPluginDeltaBp delta))]

private def takeCases (domains : Array (Array Json)) (count : Nat) : Array Json := Id.run do
  let mut cases := Array.mkEmpty count
  -- Round-robin until exhausted so even small prefixes exercise multiple domains.
  for i in [:domains.foldl (fun n rows => max n rows.size) 0] do
    for rows in domains do
      if let some next := rows[i]? then
        cases := cases.push next
        if cases.size == count then
          return cases
  return cases

def run (count : Nat) : IO Unit := do
  let domains := #[pii, quota, labor, feedback, wasm]
  let available := domains.foldl (fun n rows => n + rows.size) 0
  if count == 0 || count > available then
    throw (IO.userError s!"--count must be between 1 and {available}")
  IO.println (Json.mkObj [("schema_version", toJson (1 : Nat)),
                          ("cases", Json.arr (takeCases domains count))]).compress

end BoundaryOracle

open Lean in
private def feedbackBatchOracle : Json := Id.run do
  let signalName : FeedbackAxisSignal → String
    | .none => "none"
    | .positive => "positive"
    | .concern => "concern"
  let mut cases := #[]
  for axis in [:5] do
    for verdict in [FeedbackVerdict.accept, .modify, .reject] do
      for step in [0, 1, 3, 79, 80, 81, 82, 181, 2499, 2500, 5001, 4294967295] do
        for baseWeights in [#[1500, 1500, 1500, 1500, 1500], #[2999, 500, 3000, 501, 2499],
                            #[500, 3000, 500, 3000, 500]] do
          for baseFeatures in [#[9000, 1500, 8000, 2000, 7000], #[1000, 8500, 500, 9000, 2500],
                               #[5000, 5000, 5000, 5000, 5000], #[0, 10000, 0, 10000, 5000]] do
            for pattern in [#[FeedbackAxisSignal.none, .positive, .concern, .none, .none],
                            #[.positive, .concern, .positive, .concern, .positive],
                            #[.concern, .concern, .none, .positive, .none]] do
              let weights := rotateToAxis axis baseWeights
              let features := rotateToAxis axis baseFeatures
              let signals := rotateToAxis axis pattern
              let proposed := proposeFeedbackBatch axis verdict step weights signals
              let before := normalizedBatchScoreParts weights features
              let after := normalizedBatchScoreParts proposed features
              let direction := match compare (after.1 * before.2) (before.1 * after.2) with
                | .lt => "lower"
                | .eq => "equal"
                | .gt => "higher"
              let applies := normalizedBatchGuard verdict before after
              let applied := if applies then proposed else weights
              let appliedScore := if applies then after else before
              cases := cases.push (Json.mkObj [
                ("case_id", toJson cases.size), ("axis", toJson axis),
                ("verdict", toJson (verdictToString verdict)), ("step_bp", toJson step),
                ("weights_bp", toJson weights), ("features_bp", toJson features),
                ("signals", toJson (signals.map signalName)),
                ("proposed_weights_bp", toJson proposed), ("applied_weights_bp", toJson applied),
                ("previous_score_bp_ratio", toJson #[before.1, before.2]),
                ("proposed_score_bp_ratio", toJson #[after.1, after.2]),
                ("applied_score_bp_ratio", toJson #[appliedScore.1, appliedScore.2]),
                ("score_direction", toJson direction), ("score_changed_in_verdict_direction", toJson applies),
                ("weight_update_blocked_by_score_direction", toJson (!applies && proposed != weights))])
  return Json.mkObj [("schema_version", toJson (1 : Nat)), ("case_count", toJson cases.size),
                     ("cases", Json.arr cases)]

private def dispatchOracle : String := Id.run do
  let mut rows := #[]
  -- Inclusive terms cover 31 days, New Year, leap day and the three-year boundary.
  for endDay in [30, 31, 88, 89, 1094, 1095] do
    let cutoffs := neighboringDays endDay ++ [endDay + 30]
    for minWage in [900, 1163, 1500] do
      for orgDay in cutoffs do
        for indDay in cutoffs do
          for indef in [false, true] do
            for wage in [minWage - 1, minWage, minWage + 1] do
              for rest in [10, 11, 12] do
                rows := rows.push (laborRow rows.size ⟨endDay, orgDay, indDay, indef, wage, minWage, rest⟩)
  let joined := String.intercalate ",\n" rows.toList
  return s!"\{\"labor_vectors_count\": {rows.size}, \"labor_vectors\": [\n{joined}\n]}"

open Lean in
private def shortDispatchOracle : Json := Id.run do
  let windows : List (Option Int × Option Int) :=
    [(some 1, some 0), (some 0, some 0), (some 1, some 29), (some 0, some 29),
     (some 0, some 30), (some 1, some 32), (none, some 29), (some 0, none)]
  let mut cases := #[]
  for (startDay, endDay) in windows do
    for recordedDays in [-1, 0, 1, 29, 30, 31, 32] do
      for occupationExempt in [false, true] do
        for workerEligible in [false, true] do
          for workerVerified in [false, true] do
            let input : DispatchTermInput :=
              ⟨startDay, endDay, recordedDays, occupationExempt, workerEligible, workerVerified⟩
            cases := cases.push (Json.mkObj [
              ("case_id", toJson cases.size), ("start_day", toJson startDay), ("end_day", toJson endDay),
              ("recorded_days", toJson recordedDays), ("occupation_exempt", toJson occupationExempt),
              ("worker_eligible", toJson workerEligible), ("worker_verified", toJson workerVerified),
              ("expected_eligible", toJson (isDispatchTermEligible input))])
  return Json.mkObj [("schema_version", toJson (1 : Nat)), ("case_count", toJson cases.size),
                     ("cases", Json.arr cases)]

open Lean in
private def sharedPiiOracle : Json := Id.run do
  let mut cases := #[]
  let mode := IsolationMode.SharedPoolRls
  for principalTenant in [1, 2] do
    for resourceTenant in [1, 2] do
      let resource : StaffResource := ⟨resourceTenant, 10, 5001⟩
      for role in [TenantRole.Operator, .BranchManager, .ComplianceOfficer, .SecurityAdmin, .Viewer] do
        for consent in [false, true] do
          for jit in [false, true] do
            for used15m in [:17] do
              for used24h in [used15m, 59, 60, 61] do
                let ctx : PrincipalContext := ⟨principalTenant, 10, role, consent, jit, 15 - used15m⟩
                let remaining := if canRevealPii mode ctx resource then
                  piiRevealQuotaAfter used15m used24h else none
                cases := cases.push (Json.mkObj [
                  ("case_id", toJson (cases.size + 1)),
                  ("principal_tenant", toJson principalTenant), ("resource_tenant", toJson resourceTenant),
                  ("role", toJson (roleToString role)), ("consent", toJson consent), ("jit_ticket", toJson jit),
                  ("used_15m", toJson used15m), ("used_24h", toJson used24h),
                  ("expected_isolation_ok", toJson (checkTenantIsolation mode ctx resource)),
                  ("expected_remaining_15m_quota", toJson remaining)])
  return Json.mkObj [("schema_version", toJson (1 : Nat)), ("case_count", toJson cases.size),
                     ("cases", Json.arr cases)]

open Lean in
private def productionPolicyOracle : Json := Id.run do
  let bits := [false, true]
  let mut privileges := #[]
  for canWrite in bits do
    for canApprove in bits do
      privileges := privileges.push (Json.mkObj [
        ("can_write", toJson canWrite), ("can_approve", toJson canApprove),
        ("allowed", toJson (productionAiPrivilegesAllowed canWrite canApprove))])
  let mut auth := #[]
  for signed in bits do
    for header in bits do
      for query in bits do
        for role in bits do
          auth := auth.push (Json.mkObj [
            ("signed", toJson signed), ("header_matches", toJson header),
            ("query_matches", toJson query), ("role_matches", toJson role),
            ("allowed", toJson (signedScopeAllowed signed header query role))])
  return Json.mkObj [("privileges", Json.arr privileges), ("auth", Json.arr auth)]

private def productionRoles : List TenantRole :=
  [.Operator, .BranchManager, .ComplianceOfficer, .SecurityAdmin, .Viewer]

open Lean in
private def publicationHistoryOracle : Json := Id.run do
  let histories : List (List PublicationAction) := [
    [.stage 1, .approve 1, .editPayload, .approve 1, .editSource, .approve 1, .stage 2, .approve 2],
    [.stage 2, .approve 2, .approve 1, .stage 1, .stage 1, .approve 1, .rollbackRevision],
    [.editSource, .editSource, .stage 1, .stage 2, .stage 3, .approve 3],
    [.editPayload, .stage 1, .editSource, .approve 2, .stage 2, .editPayload, .approve 2, .editSource],
    [.stage 1, .approve 1, .editSource, .stage 2, .approve 1, .approve 2, .rollbackRevision]
  ]
  let mut cases := #[]
  for jobOrder in [true, false] do
    for history in histories do
      let mut state : PublicationState := ⟨1, false, false⟩
      let mut steps := #[]
      for action in history do
        let (name, target) := match action with
          | .stage revision => ("stage", revision)
          | .approve revision => ("approve", revision)
          | .editPayload => ("edit_payload", state.revision)
          | .editSource => ("edit_source", state.revision)
          | .rollbackRevision => ("rollback_revision", state.revision - 1)
        let (accepted, next) := publicationStep state action
        state := next
        steps := steps.push (Json.mkObj [
          ("action", toJson name), ("target", toJson target), ("accepted", toJson accepted),
          ("revision", toJson next.revision), ("visible", toJson (publishedRevision next))])
      cases := cases.push (Json.mkObj [
        ("case_id", toJson cases.size), ("job_order", toJson jobOrder), ("steps", Json.arr steps)])
  return Json.arr cases

open Lean in
private def demoCandidateOracle : Json := Id.run do
  let rolesAndCredentials : List (Bool × List String × List String) := [
    (true, [], []), (true, ["看護師"], ["准看護師免許"]), (true, ["看護師", "保健師"], ["看護師"]),
    (true, [""], []), (true, [""], ["資格"]), (false, ["看護師"], [])]
  let mut cases := #[]
  for sameTenant in [false, true] do
    for laborCompliant in [false, true] do
      for status in ["open", "", "closed", "Open"] do
        for slots in [0, 1] do
          for minimum in [none, some 0, some 1500] do
            for offered in [-1, 1499, 1500, 1501] do
              for (regulated, required, held) in rolesAndCredentials do
                let input : DemoCandidateInput :=
                  ⟨sameTenant, laborCompliant, status, slots, minimum, offered, regulated, required, held⟩
                cases := cases.push (Json.mkObj [
                  ("same_tenant", toJson sameTenant), ("labor_compliant", toJson laborCompliant),
                  ("status", toJson status), ("slots", toJson slots),
                  ("minimum_wage", toJson minimum), ("offered_wage", toJson offered),
                  ("regulated", toJson regulated), ("required", toJson required), ("held", toJson held),
                  ("expected", toJson (demoCandidateEligible input))])
  return Json.arr cases

open Lean in
private def productionCandidateOracle : Json := Id.run do
  let good : ProductionCandidateInput := {
    status := "open", staffStatus := "available", availableDay := 0, commuteMinutes := some 20,
    commuteLimit := 20, desiredWage := 1500, maxPay := 1500, regionalWage := 1163,
    wageEffectiveDay := 0, minPay := 1163, required := ["CERT-A", "CERT-B"], verified := ["CERT-A", "CERT-B"]
  }
  let mut inputs := #[
    { good with status := "filled" }, { good with staffStatus := "placed" },
    { good with commuteMinutes := none }, { good with wageEffectiveDay := 1 },
    { good with regionalWage := 0 }, { good with availableDay := -1 },
    { good with required := ["CERT-A", "CERT-A"], verified := ["CERT-A"] },
    { good with required := [], verified := [] }]
  for status in ["open", "closed"] do
    for staffStatus in ["available", "unavailable"] do
      for availableDay in [0, 1] do
        for commuteLimit in [19, 20] do
          for desiredWage in [1500, 1501] do
            for minPay in [1162, 1163] do
              for verified in [good.verified, ["CERT-A", "CERT-B-extra"]] do
                inputs := inputs.push {
                  good with
                  status := status
                  staffStatus := staffStatus
                  availableDay := availableDay
                  commuteLimit := commuteLimit
                  desiredWage := desiredWage
                  minPay := minPay
                  verified := verified
                }
  let cases := inputs.mapIdx fun id input => Json.mkObj [
    ("case_id", toJson id), ("status", toJson input.status), ("staff_status", toJson input.staffStatus),
    ("available_day", toJson input.availableDay), ("has_route", toJson input.commuteMinutes.isSome),
    ("commute_limit", toJson input.commuteLimit), ("desired_wage", toJson input.desiredWage),
    ("max_pay", toJson input.maxPay), ("regional_wage", toJson input.regionalWage),
    ("wage_effective_day", toJson input.wageEffectiveDay), ("min_pay", toJson input.minPay),
    ("required", toJson input.required), ("verified", toJson input.verified),
    ("expected", toJson (productionCandidateEligible input))]
  return Json.arr cases

open Lean in
private def productionCandidateSearchOracle : Json := Id.run do
  let windows : List (Nat × Option Int × Option String) :=
    [ (0, none, some "prohibited"), (25, none, some "ranked"),
      (25, some (-1), some "ranked"), (25, some 0, some "ranked"),
      (25, some 1, some "ranked"), (25, some 24, some "ranked"),
      (25, some 25, some "ranked"), (25, some 26, some "ranked"),
      (25, some 1001, some "ranked"), (25000, some 1000, none),
      (25001, some 1, some "oversized") ]
  return toJson (windows.map fun (eligible, requested, route) => Json.mkObj [
    ("eligible", toJson eligible), ("requested", toJson requested),
    ("expected", toJson (productionCandidateSearchWindow eligible requested)),
    ("route", toJson route)])

open Lean in
private def boundedDispatchGraphOracle : Json :=
  let cases : List (String × List String × List Nat) := [
    ("empty_input", [], []),
    ("unknown_unverified", ["unknown", "unverified"], []),
    ("single_order", ["a1"], [125]),
    ("multiple_orders_and_branches", ["a1", "a2", "b1", "unverified", "unknown"], [250, 125]),
    ("reordered_and_duplicated", ["b1", "unknown", "a2", "a1", "unverified", "b1", "a1"], [250, 125]),
    ("exact_cap", ["a", "b", "unverified", "unknown"], [12500, 12500]),
    ("cap_plus_one", ["a", "b", "extra"], [12500, 12501]),
    ("well_over_cap", ["c", "extra", "b", "a"], [12500, 12501, 12500]),
    ("hidden_by_tenant_rls", ["a1"], [])
  ]
  toJson (cases.map fun (id, groups, populations) =>
    let rows := boundedDispatchEdges (populations.map (fun n => List.replicate n ())) (fun _ _ => ())
    let (count, edge) := rows.head!
    Json.mkObj [("case_id", toJson id), ("requested_groups", toJson groups),
      ("expected_eligible_count", toJson count), ("expected_rows", toJson rows.length),
      ("expected_has_edges", toJson edge.isSome)])

open Lean in
private def candidateScoreCaptureOracle : Json := Id.run do
  let cases : List (String × Bool × Option Bool × Nat × Bool) :=
    [ ("fresh", true, none, 1, true), ("replay", true, some true, 1, true),
      ("wrong_actor", true, some false, 1, true), ("wrong_pair", true, some false, 1, true),
      ("stale", false, none, 1, true), ("stamp", false, none, 1, true),
      ("tenant", false, none, 1, true), ("unassigned", false, none, 1, true),
      ("prohibited", true, none, 0, false), ("unqualified", true, none, 1, false),
      ("oversized", true, none, 25001, true) ]
  return toJson (cases.map fun (id, authorized, prior, population, scored) => Json.mkObj [
    ("id", toJson id), ("expected", toJson (candidateScoreCapture authorized prior population scored))])

open Lean in
private def candidateEvaluationOracle : Json := Id.run do
  let allowedScope : CandidateEvaluationScope := {}
  let decision : CandidateEvaluationDecision := ⟨some "ACCEPT", some "SKILL_FIT"⟩
  let prior : Option CandidateEvaluationRecord := some ⟨decision, 1⟩
  let mut cases : Array (String × CandidateEvaluationScope × CandidateEvaluationDecision ×
      Option CandidateEvaluationRecord) := #[
    ("branch_manager", allowedScope, decision, none),
    ("historical_evidence", allowedScope, decision, none),
    ("replay", allowedScope, decision, prior),
    ("conflict_reason", allowedScope, { decision with reasonCode := some "COMMUTE" }, prior),
    ("conflict_verdict", allowedScope, { decision with verdict := some "MODIFY" }, prior),
    ("invalid_verdict", allowedScope, { decision with verdict := some "accept" }, none),
    ("invalid_reason", allowedScope, { decision with reasonCode := some "WORK_STYLE" }, none),
    ("null_verdict", allowedScope, { decision with verdict := none }, none),
    ("null_reason", allowedScope, { decision with reasonCode := none }, none),
    ("invalid_retry", allowedScope, { decision with reasonCode := some "" }, prior),
    ("stale_generation", { allowedScope with currentRoute := false }, decision, prior),
    ("wrong_stamp", { allowedScope with currentRoute := false }, decision, prior),
    ("tenant_mismatch", { allowedScope with sameTenant := false }, decision, prior),
    ("inactive_tenant", { allowedScope with activeTenant := false }, decision, none),
    ("actor_mismatch", { allowedScope with sameActor := false }, decision, prior),
    ("non_matching_claim", { allowedScope with matchingRole := false }, decision, prior),
    ("membership_role_mismatch", { allowedScope with matchingRole := false }, decision, prior),
    ("inactive_member", { allowedScope with activeMember := false }, decision, none),
    ("unassigned_branch", { allowedScope with assignedBranch := false }, decision, none),
    ("wrong_owner", { allowedScope with ownsSnapshot := false }, decision, prior),
    ("missing_snapshot", { allowedScope with ownsSnapshot := false }, decision, none),
    ("order_moved", { allowedScope with orderInBranch := false }, decision, prior),
    ("staff_moved", { allowedScope with staffInBranch := false }, decision, prior),
    ("read_committed", { allowedScope with stableSnapshot := false }, decision, none)]
  for verdict in ["ACCEPT", "MODIFY", "REJECT"] do
    for reason in ["SKILL_FIT", "COMMUTE", "COMPENSATION", "AVAILABILITY", "VERIFIED_REQUIREMENTS"] do
      cases := cases.push (s!"fresh_{verdict}_{reason}", allowedScope, ⟨some verdict, some reason⟩, none)
  return toJson (cases.map fun (id, scope, input, existing) =>
    let expected := match candidateEvaluationStep scope input existing 2 with
      | .unstable => "55000"
      | .invalid => "22023"
      | .unavailable => "P0002"
      | .conflict => "23505"
      | .inserted _ => "inserted"
      | .replayed _ => "replayed"
    Json.mkObj [("id", toJson id), ("verdict", toJson input.verdict),
      ("reason_code", toJson input.reasonCode), ("expected", toJson expected)])

private def demoPiiClassName : DemoPiiClass → String
  | .classA => "ClassA"
  | .classB => "ClassB"
  | .classC => "ClassC"

private def demoPiiDecisionName : DemoPiiDecision → String
  | .allow => "ALLOW"
  | .crossTenant => "DENY_CROSS_TENANT"
  | .wrongStamp => "DENY_STAMP_MISMATCH"
  | .insufficientRole => "DENY_INSUFFICIENT_ROLE"
  | .missingJit => "DENY_MISSING_JIT_TICKET"
  | .velocityLimit => "DENY_VELOCITY_LIMIT"
  | .fabricProhibited => "DENY_FABRIC_PII_PROHIBITED"

open Lean in
private def demoPiiOracle : Json := Id.run do
  let mut cases := #[]
  for mode in [IsolationMode.SharedPoolRls, .DeploymentStamp] do
    for sameTenant in [false, true] do
      for sameStamp in [false, true] do
        for role in productionRoles do
          for piiClass in [DemoPiiClass.classA, .classB, .classC] do
            for jit in [false, true] do
              for (used, cap) in [(0, 0), (0, 1), (1, 1), (2, 1)] do
                let raw := demoPiiDecision mode role piiClass sameTenant sameStamp jit (decide (used < cap))
                let (decision, count) := demoDisclosure mode role piiClass sameTenant sameStamp jit used cap
                cases := cases.push (Json.mkObj [
                  ("mode", toJson (modeToString mode)), ("same_tenant", toJson sameTenant),
                  ("same_stamp", toJson sameStamp), ("role", toJson (roleToString role)),
                  ("pii_class", toJson (demoPiiClassName piiClass)), ("jit", toJson jit),
                  ("used", toJson used), ("cap", toJson cap),
                  ("policy_decision", toJson (demoPiiDecisionName raw)),
                  ("service_decision", toJson (demoPiiDecisionName decision)), ("count", toJson count)])
  return Json.arr cases

open Lean in
private def runtimeMembershipOracle : Json := Id.run do
  let contexts : List (Nat × Bool × Option IsolationMode) := [
    (1, true, some .SharedPoolRls), (2, false, some .SharedPoolRls),
    (3, false, some .SharedPoolRls), (4, false, some .SharedPoolRls),
    (5, true, some .DeploymentStamp), (6, true, none), (7, true, some .SharedPoolRls)]
  let mut cases := #[]
  for (tenant, active, placement) in contexts do
    let mut actors := ((List.range productionRoles.length).zip productionRoles).map fun (idx, role) =>
      (idx + 1, some (role, true), [1])
    if tenant == 1 then
      actors := actors ++ [
        (6, some (.Operator, false), [1]), (7, none, []), (8, some (.Operator, true), []),
        (9, some (.Operator, true), [1, 2]), (10, some (.Operator, true), [2]), (11, none, [])]
    if tenant == 7 then
      actors := actors ++ [(11, some (.Operator, true), [1])]
    for (actor, membership, assigned) in actors do
      for role in if tenant == 1 then productionRoles else [.Operator] do
        for sharedStamp in if tenant == 1 && actor == 1 then [true, false] else [true] do
          let allowed := productionMembershipAllowed sharedStamp active placement role membership
          let visibleBranches := if allowed then
            [1, 2].filter (fun branch => productionBranchVisible tenant tenant branch assigned)
            else []
          cases := cases.push (Json.mkObj [
            ("tenant", toJson tenant), ("actor", toJson actor), ("role", toJson (roleToString role)),
            ("shared_stamp", toJson sharedStamp), ("allowed", toJson allowed),
            ("allocation_allowed", toJson (allowed && productionCanAllocate role)),
            ("visible_branches", toJson visibleBranches)])
  return Json.arr cases

private def tokenDecisionName : TokenClaimDecision → String
  | .malformed => "AUTH_MALFORMED_BEARER_TOKEN"
  | .invalidSignature => "AUTH_INVALID_SIGNATURE"
  | .expired => "AUTH_EXPIRED_TOKEN"
  | .invalidRole => "AUTH_INVALID_ROLE_CLAIM"
  | .accepted => "accepted"

open Lean in
private def tokenClaimsOracle : Json := Id.run do
  let expiryCases : List (String × Option Nat) := [
    ("0", some 0), ("99", some 99), ("100", some 100), ("101", some 101),
    ("  +0100  ", some 100), ("18446744073709551615", some 18446744073709551615),
    ("18446744073709551616", none), ("-1", none), ("", none), ("1_00", none)]
  let roleCases := productionRoles.map (fun role => (roleToString role, true)) ++
    [(" FabricAnalyticsReader ", true), ("operator", false), ("", false)]
  let mut cases := #[]
  for shape in ["v1", "wrong_version", "missing_field", "extra_field"] do
    for (principal, tenant, stamp) in [
      (" actor ", " tenant ", " shared "), (" ", "tenant", "shared"),
      ("actor", " ", "shared"), ("actor", "tenant", " ")] do
      let required := !(principal.trim.isEmpty || tenant.trim.isEmpty || stamp.trim.isEmpty)
      for (rawExpiry, expiry) in expiryCases do
        for (rawRole, known) in roleCases do
          for valid in if shape == "missing_field" then [false] else [true, false] do
            let expected := tokenClaimDecision (shape == "v1") required valid known expiry 100
            cases := cases.push (Json.mkObj [
              ("shape", toJson shape), ("principal", toJson principal), ("tenant", toJson tenant),
              ("stamp", toJson stamp), ("raw_expiry", toJson rawExpiry),
              ("signed_expiry", toJson (expiry.getD 0)), ("raw_role", toJson rawRole),
              ("valid_signature", toJson valid), ("expected", toJson (tokenDecisionName expected))])
  return Json.arr cases

open Lean in
private def aiReviewOracle : Json := Id.run do
  let bits := [false, true]
  let mut cases := #[]
  for jobOrder in bits do
    for currentSource in bits do
      for sameJson in bits do
        for sameEmbedding in bits do
          for quarantined in bits do
            for humanApproval in bits do
              for flag in bits do
                for confidenceBp in [8499, 8500, 10000, 10001] do
                  let input : AiReviewInput :=
                    ⟨currentSource, sameJson, sameEmbedding, quarantined, humanApproval, jobOrder, flag, confidenceBp⟩
                  cases := cases.push (Json.mkObj [
                    ("case_id", toJson cases.size),
                    ("job_order", toJson jobOrder), ("current_source", toJson currentSource),
                    ("same_json", toJson sameJson), ("same_embedding", toJson sameEmbedding),
                    ("quarantined", toJson quarantined), ("human_approval", toJson humanApproval),
                    ("negative_discrimination_flag", toJson flag), ("confidence_bp", toJson confidenceBp),
                    ("expected_approved", toJson (aiReviewAllowed input))])
  return Json.mkObj [("schema_version", toJson (1 : Nat)), ("case_count", toJson cases.size),
                     ("cases", Json.arr cases)]

open Lean in
private def allocationOracle : Json := Id.run do
  let scores : List (Option Nat) := [none, some 0, some 1, some 10000]
  let choices := fun (row : List (Option Nat)) =>
    none :: row.enum.filterMap (fun (job, score) => score.map (fun bp => some (job, bp)))
  let mut cases := #[]
  for cap0 in [:3] do
    for cap1 in [:3] do
      for a in scores do
        for b in scores do
          for c in scores do
            for d in scores do
              let mut feasible := []
              for first in choices [a, b] do
                for second in choices [c, d] do
                  let assigned := [first, second].filterMap id
                  let loads := [(assigned.countP fun edge => edge.1 == 0, cap0),
                                (assigned.countP fun edge => edge.1 == 1, cap1)]
                  if assignmentLoadsAllowed [] loads then
                    feasible := (assigned.length, (assigned.map Prod.snd).sum) :: feasible
              let (cardinality, utility) := bestAssignmentObjective feasible
              cases := cases.push (Json.mkObj [
                ("case_id", toJson cases.size), ("job_caps", toJson [cap0, cap1]),
                ("scores_bp", toJson [[a, b], [c, d]]),
                ("expected_cardinality", toJson cardinality), ("expected_utility_bp", toJson utility)])
  return Json.mkObj [("schema_version", toJson (1 : Nat)), ("case_count", toJson cases.size),
                     ("cases", Json.arr cases)]

open Lean in
private def demoPlacementOracle : Json := Id.run do
  let bits := [false, true]
  let mut cases := #[]
  for (monthlyCap, annualCap) in [(2400, 20000), (6001, 24000)] do
    let monthly := [monthlyCap - 1, monthlyCap, monthlyCap + 1, 2699, 2700, 2701, 5999, 6000, 6001].eraseDups
    let annual := [annualCap - 1, annualCap, annualCap + 1, 21599, 21600, 21601]
    let limits := [(0, 0, 0, 0)] ++ monthly.map (fun m => (m, 0, 0, 0)) ++
      annual.map (fun y => (0, y, 0, 0)) ++ [5, 6, 7].map (fun m => (0, 0, m, 0)) ++
      [1, 2, 3].map (fun d => (0, 0, 0, d))
    for (m, y, specialMonths, holidays) in limits do
      for special in bits do
        for permitted in bits do
          for formerEmployee in bits do
            for clientDays in [1094, 1095, 1096] do
              let inp : CandidatePlacementInput :=
                ⟨permitted, special, monthlyCap, annualCap, 6, 2, m, y, specialMonths, holidays, clientDays, formerEmployee⟩
              cases := cases.push (Json.mkObj [
                ("case_id", toJson cases.size),
                ("is_dispatch_permitted_job", toJson permitted), ("has_special_clause", toJson special),
                ("max_monthly_overtime_min", toJson monthlyCap), ("max_annual_overtime_min", toJson annualCap),
                ("max_special_months_count", toJson (6 : Nat)), ("max_holiday_work_days", toJson (2 : Nat)),
                ("expected_monthly_overtime_min", toJson m), ("expected_annual_overtime_min", toJson y),
                ("expected_special_months_count", toJson specialMonths), ("expected_holiday_work_days", toJson holidays),
                ("days_already_dispatched_at_client", toJson clientDays),
                ("is_former_direct_employee_within_1yr", toJson formerEmployee),
                ("expected_agreement", toJson (isThreeSixCompliant inp)),
                ("expected_placement", toJson (isLaborLawCompliant inp))])
  return Json.mkObj [("schema_version", toJson (1 : Nat)), ("case_count", toJson cases.size),
                     ("cases", Json.arr cases)]

def main (args : List String) : IO Unit := do
  match args with
  | [] => legacyMain false
  | ["--stdout"] => legacyMain true
  | ["--shared-pii"] => IO.println sharedPiiOracle.compress
  | ["--dispatch"] => IO.println dispatchOracle
  | ["--short-dispatch"] => IO.println shortDispatchOracle.compress
  | ["--feedback-batch"] => IO.println feedbackBatchOracle.compress
  | ["--feedback-note"] => FeedbackNoteOracle.main
  | ["--wasm-host-admission"] => IO.println WasmAdmissionOracle.json.compress
  | ["--governance-tags"] => IO.println GovernanceTagOracle.json.compress
  | ["--analytics-cohort"] => IO.println AnalyticsCohortOracle.json.compress
  | ["--audit-chain"] => IO.println AuditChainOracle.json.compress
  | ["--matching-feature-score"] => MatchingFeatureScoreOracle.main
  | ["--stamp-generation"] => StampGenerationOracle.main
  | ["--stamp-cutover"] => StampGenerationOracle.mainCutover
  | ["--stamp-routing"] => StampGenerationOracle.mainRouting
  | ["--stamp-publication"] => StampGenerationOracle.mainPublication
  | ["--allocation-certificate"] => IO.println AllocationCertificateOracle.data.compress
  | ["--recovery-reconciliation"] => RecoveryReconciliationOracle.main
  | ["--release-admission"] => ReleaseAdmissionOracle.main
  | ["--production-policy"] => IO.println productionPolicyOracle.compress
  | ["--runtime-membership"] => IO.println runtimeMembershipOracle.compress
  | ["--token-claims"] => IO.println tokenClaimsOracle.compress
  | ["--demo-pii"] => IO.println demoPiiOracle.compress
  | ["--pii-authorization"] => IO.println PiiAuthorizationOracle.json.compress
  | ["--demo-candidate"] => IO.println demoCandidateOracle.compress
  | ["--production-candidate"] => IO.println productionCandidateOracle.compress
  | ["--production-candidate-search"] => IO.println productionCandidateSearchOracle.compress
  | ["--bounded-dispatch-graph"] => IO.println boundedDispatchGraphOracle.compress
  | ["--candidate-score-capture"] => IO.println candidateScoreCaptureOracle.compress
  | ["--candidate-evaluations"] => IO.println candidateEvaluationOracle.compress
  | ["--publication-history"] => IO.println publicationHistoryOracle.compress
  | ["--ai-review"] => IO.println aiReviewOracle.compress
  | ["--allocation"] => IO.println allocationOracle.compress
  | ["--demo-placement"] => IO.println demoPlacementOracle.compress
  | ["--count", value] =>
    match value.toNat? with
    | some count => BoundaryOracle.run count
    | none => throw (IO.userError "--count requires a positive decimal integer")
  | _ => throw (IO.userError "Usage: lake exe oracle-gen [--stdout | --count N | --shared-pii | --dispatch | --short-dispatch | --feedback-batch | --feedback-note | --wasm-host-admission | --governance-tags | --analytics-cohort | --audit-chain | --matching-feature-score | --stamp-generation | --stamp-cutover | --stamp-routing | --stamp-publication | --allocation-certificate | --recovery-reconciliation | --release-admission | --production-policy | --runtime-membership | --token-claims | --demo-pii | --pii-authorization | --demo-candidate | --production-candidate | --production-candidate-search | --bounded-dispatch-graph | --candidate-score-capture | --candidate-evaluations | --publication-history | --ai-review | --allocation | --demo-placement]")
