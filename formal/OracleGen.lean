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

def main : IO Unit := do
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

  let mut laborRows : List String := []
  let mut lCaseId : Nat := 0
  for endDay in [365, 1095, 1096, 1200] do
    for orgDay in [1095, 1200] do
      for indDay in [1095] do
        for indef in [true, false] do
          for wage in [1120, 1163, 1450] do
            for rest in [9, 11, 14] do
              let inp : DispatchComplianceInput := {
                dispatchEndDay := endDay,
                orgUnitConflictDay := orgDay,
                individualConflictDay := indDay,
                isIndefiniteEmployment := indef,
                offeredWageYen := wage,
                regionalMinWageYen := 1163,
                restHoursBeforeShift := rest
              }
              let ok := isLegallyFeasibleEdge inp
              let row := s!"    \{\"case_id\": {lCaseId}, \"dispatch_end_day\": {endDay}, \"org_conflict_day\": {orgDay}, \"ind_conflict_day\": {indDay}, \"is_indefinite\": {boolJson indef}, \"offered_wage\": {wage}, \"min_wage\": 1163, \"rest_hours\": {rest}, \"expected_feasible\": {boolJson ok}}"
              laborRows := row :: laborRows
              lCaseId := lCaseId + 1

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
  let laborJoined := String.intercalate ",\n" laborRows.reverse
  let learnJoined := String.intercalate ",\n" learnRows.reverse
  let wasmJoined := String.intercalate ",\n" wasmRows.reverse

  let jsonOut := s!"\{\n  \"generator\": \"Lean 4.15.0 StaffMatchingSpec OracleGen\",\n  \"theorems_verified\": [\n    \"cross_tenant_zero_leakage\",\n    \"cross_stamp_zero_leakage\",\n    \"pii_reveal_authorized\",\n    \"security_admin_cannot_reveal_pii\",\n    \"viewer_cannot_reveal_pii\",\n    \"zero_velocity_tokens_blocks_pii\",\n    \"labour_law_conflict_hard_constraint\",\n    \"individual_conflict_date_hard_constraint\",\n    \"minimum_wage_hard_constraint\",\n    \"feedback_monotone_shift_positive\",\n    \"feedback_monotone_shift_negative\",\n    \"wasm_delta_bounded_clamp\"\n  ],\n  \"pii_vectors_count\": {caseId},\n  \"labor_vectors_count\": {lCaseId},\n  \"pii_vectors\": [\n{piiJoined}\n  ],\n  \"labor_vectors\": [\n{laborJoined}\n  ],\n  \"learning_vectors\": [\n{learnJoined}\n  ],\n  \"wasm_clamp_vectors\": [\n{wasmJoined}\n  ]\n}\n"
  IO.FS.writeFile "../contracts/lean-oracle-vectors.json" jsonOut
  IO.println s!"[OK] Lean 4 Oracle generated {caseId} PII vectors and {lCaseId} Labor Law vectors -> ../contracts/lean-oracle-vectors.json"
