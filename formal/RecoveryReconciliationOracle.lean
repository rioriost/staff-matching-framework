import StaffMatchingSpec.RecoveryReconciliation
import Lean.Data.Json

open Lean (Json toJson)
open StaffMatchingSpec.RecoveryReconciliation

namespace RecoveryReconciliationOracle

private def reasonName : Reason → String
  | .missingHorizonDb => "missing_horizondb"
  | .unverifiedHorizonDb => "unverified_horizondb"
  | .missingBlob => "missing_blob"
  | .missingOneLake => "missing_onelake"
  | .blobMismatch => "blob_mismatch"
  | .oneLakeMismatch => "onelake_mismatch"

private def row (horizonPresent : Bool) (horizon blob onelake : Option Nat) : Json :=
  Json.mkObj [
    ("horizon_present", toJson horizonPresent),
    ("horizon", toJson horizon),
    ("blob", toJson blob),
    ("onelake", toJson onelake),
    ("reason", toJson ((classify horizonPresent horizon blob onelake).map reasonName))]

private def discrepancyCases : List Json :=
  let fingerprints : List (Option Nat) := [none, some 1, some 2]
  [false, true].flatMap fun horizonPresent =>
  fingerprints.flatMap fun horizon =>
  fingerprints.flatMap fun blob =>
  fingerprints.map fun onelake => row horizonPresent horizon blob onelake

private def scopeFields (scope : Scope) : List (String × Json) :=
  [("tenant_id", toJson scope.tenantId), ("recovery_id", toJson scope.recoveryId),
   ("generation", toJson scope.generation)]

private def envelopeJson (envelope : Envelope) : Json :=
  Json.mkObj (scopeFields envelope.scope ++
    [("complete", toJson envelope.complete), ("validated", toJson envelope.validated)])

private def admissionCases : List Json :=
  let request : Scope := ⟨"tenant-a", "run-a", 2⟩
  let ready : Envelope := ⟨request, true, true⟩
  let current := some request.generation
  let wrongTenant := { ready with scope := { request with tenantId := "tenant-b" } }
  let wrongRun := { ready with scope := { request with recoveryId := "run-b" } }
  let wrongGeneration := { ready with scope := { request with generation := 3 } }
  let incomplete := { ready with complete := false }
  let unvalidated := { ready with validated := false }
  let zeroRequest := { request with generation := 0 }
  let zeroEnvelope := { ready with scope := zeroRequest }
  let cases : List (String × Scope × Envelope × Envelope × Option Nat) :=
    [("admitted", request, ready, ready, current),
     ("blob_wrong_tenant", request, wrongTenant, ready, current),
     ("blob_wrong_run", request, wrongRun, ready, current),
     ("blob_wrong_generation", request, wrongGeneration, ready, current),
     ("onelake_wrong_tenant", request, ready, wrongTenant, current),
     ("onelake_wrong_run", request, ready, wrongRun, current),
     ("onelake_wrong_generation", request, ready, wrongGeneration, current),
     ("both_wrong_tenant", request, wrongTenant, wrongTenant, current),
     ("blob_incomplete", request, incomplete, ready, current),
     ("blob_unvalidated", request, unvalidated, ready, current),
     ("onelake_incomplete", request, ready, incomplete, current),
     ("onelake_unvalidated", request, ready, unvalidated, current),
     ("local_placement_missing", request, ready, ready, none),
     ("local_generation_changed", request, ready, ready, some 3),
     ("zero_generation", zeroRequest, zeroEnvelope, zeroEnvelope, some 1)]
  cases.map fun (name, scope, blob, onelake, localGeneration) =>
    Json.mkObj [
      ("case", toJson name),
      ("scope", Json.mkObj (scopeFields scope)),
      ("blob", envelopeJson blob),
      ("onelake", envelopeJson onelake),
      ("local_generation", toJson localGeneration),
      ("admitted", toJson (admits scope blob onelake localGeneration))]

def main : IO Unit :=
  IO.println (Json.mkObj [("documents", toJson discrepancyCases), ("admission", toJson admissionCases)]).compress

end RecoveryReconciliationOracle
