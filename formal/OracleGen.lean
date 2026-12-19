import StaffMatchingSpec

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

private def normalizedFeedbackRow (caseId axis : Nat) (verdict : FeedbackVerdict) (step : Nat)
    (weights features : Array Nat) : String := Id.run do
  let before := weights[axis]!
  let after := updateWeightBp before verdict step
  let feature := features[axis]!
  let mut otherWeight := 0
  let mut otherWeightedFeatures := 0
  for i in [:weights.size] do
    if i != axis then
      otherWeight := otherWeight + weights[i]!
      otherWeightedFeatures := otherWeightedFeatures + weights[i]! * features[i]!
  let (beforeNum, beforeDen) := normalizedScoreParts before feature otherWeight otherWeightedFeatures
  let (afterNum, afterDen) := normalizedScoreParts after feature otherWeight otherWeightedFeatures
  let direction := match compare (normalizedScoreCrossDelta before after feature otherWeight otherWeightedFeatures) 0 with
    | .lt => "lower"
    | .eq => "equal"
    | .gt => "higher"
  return s!"    \{\"case_id\": {caseId}, \"axis\": {axis}, \"verdict\": \"{verdictToString verdict}\", \"step_bp\": {step}, \"weights_bp\": {weights.toList}, \"features_bp\": {features.toList}, \"updated_weights_bp\": {(weights.set! axis after).toList}, \"previous_score_bp_ratio\": [{beforeNum}, {beforeDen}], \"updated_score_bp_ratio\": [{afterNum}, {afterDen}], \"expected_score_direction\": \"{direction}\"}"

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

def main (args : List String) : IO Unit := do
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
  match args with
  | ["--stdout"] => IO.print jsonOut
  | [] =>
    IO.FS.writeFile "../contracts/lean-oracle-vectors.json" jsonOut
    IO.println s!"[OK] Lean 4 Oracle generated {caseId} PII, {piiQuotaCases.length} PII quota, {lCaseId} Labor Law and {normalizedFeedbackCases.length} normalized feedback vectors -> ../contracts/lean-oracle-vectors.json"
  | _ => throw (IO.userError "Usage: lean --run OracleGen.lean [-- --stdout]")
