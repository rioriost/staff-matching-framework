import StaffMatchingSpec.StampGeneration
import Lean.Data.Json

open StaffMatchingSpec.StampGeneration
open Lean (Json toJson)

namespace StampGenerationOracle

private def fixtures : List (Nat × Option Placement) :=
  [(1, some ⟨1, true⟩), (2, some ⟨2, true⟩), (3, some ⟨2, false⟩), (4, none)]

private def credentials : List (Bool × Bool × Nat) :=
  [(true, true, 1), (true, false, 1), (true, false, 2), (true, false, 3),
    (true, false, 9223372036854775807), (false, false, 2)]

def main : IO Unit := do
  let vectors := fixtures.flatMap fun (tenant, placement) =>
    credentials.map fun (shared, legacy, generation) =>
      Json.mkObj [("tenant", toJson tenant), ("shared_stamp", toJson shared),
        ("legacy", toJson legacy), ("generation", toJson generation),
        ("allowed", toJson (routes shared legacy placement generation))]
  IO.println (toJson vectors).compress

private def cutoverScenarios : List (String × List CrossDatabase.Event) :=
  [("staged", []),
   ("source_aborted", [.beginFence, .restartFromDurable]),
   ("source_committed", [.beginFence, .commitFence]),
   ("awaiting_verification", [.beginFence, .commitFence, .exportReceipt]),
   ("verified", [.beginFence, .commitFence, .exportReceipt, .verifyCopy true]),
   ("target_aborted", [.beginFence, .commitFence, .exportReceipt, .verifyCopy true,
      .beginActivation true, .restartFromDurable]),
   ("target_committed", [.beginFence, .commitFence, .exportReceipt, .verifyCopy true,
      .beginActivation true, .commitActivation]),
   ("restarted", [.beginFence, .commitFence, .exportReceipt, .verifyCopy true,
      .beginActivation true, .commitActivation, .restartFromDurable])]

private def sourceId := "fcd00000-0000-0000-0000-000000000001"
private def targetId := "fcd00000-0000-0000-0000-000000000002"
private def routedTenant := "11111111-1111-1111-1111-111111111111"
private def neighborTenant := "fcd20000-0000-0000-0000-000000000003"

private def routeCases (state : CrossDatabase.State) (includeEmptyStamp : Bool) : List Json :=
  let sourceOpen := CrossDatabase.sourceOpen state
  let targetOpen := CrossDatabase.targetOpen state
  let requests : List (Bool × String × String × Nat) :=
    [(true, routedTenant, "shared", 1), (true, routedTenant, "shared", 3),
     (true, routedTenant, sourceId, 1), (true, neighborTenant, "shared", 1),
     (false, routedTenant, targetId, 3), (false, routedTenant, "shared", 3),
     (false, routedTenant, sourceId, 3),
     (false, routedTenant, "FCD00000-0000-0000-0000-000000000002", 3),
     (false, routedTenant, "", 3), (false, routedTenant, targetId, 1),
     (false, routedTenant, targetId, 2), (false, routedTenant, targetId, 4),
     (false, neighborTenant, "shared", 1), (false, neighborTenant, targetId, 1)]
  (requests.filter fun (_, _, stamp, _) => includeEmptyStamp || !stamp.isEmpty).map fun (source, tenant, stamp, generation) =>
    let endpoint := if source then "source" else "target"
    let config : Routing.Authority := if source then ⟨sourceId, none⟩ else ⟨targetId, some routedTenant⟩
    let active : List Routing.ActiveTarget := if !source && targetOpen then [⟨routedTenant, targetId, 3⟩] else []
    let placement : Placement :=
      if tenant = neighborTenant then ⟨1, true⟩
      else if source then (if sourceOpen then ⟨1, true⟩ else ⟨3, false⟩)
      else if targetOpen then ⟨3, true⟩ else ⟨2, false⟩
    Json.mkObj [("database", toJson endpoint), ("tenant", toJson (if tenant = routedTenant then "primary" else "other")),
      ("stamp", toJson stamp),
      ("generation", toJson generation), ("allowed", toJson (Routing.allows (some placement) (some config) active tenant stamp generation))]

def mainRouting : IO Unit := do
  let some (_, events) := cutoverScenarios.find? fun (name, _) => name = "target_committed" |
    throw (IO.userError "Missing terminal routing checkpoint")
  let some terminal := events.foldlM CrossDatabase.advance {} |
    throw (IO.userError "Invalid terminal routing checkpoint")
  IO.println (toJson (routeCases terminal false)).compress

def mainCutover : IO Unit := do
  let mut cases := []
  for (name, events) in cutoverScenarios do
    let some state := events.foldlM CrossDatabase.advance {} |
      throw (IO.userError s!"Invalid cutover oracle trace: {name}")
    cases := cases ++ [Json.mkObj [
      ("case", toJson name), ("source_open", toJson (CrossDatabase.sourceOpen state)),
      ("target_open", toJson (CrossDatabase.targetOpen state)),
      ("route_cases", toJson (routeCases state true))]]
  IO.println (toJson cases).compress

def mainPublication : IO Unit := do
  let placement : Option Placement := some ⟨1, true⟩
  let prepared : Publication.PreparedSource := ⟨sourceId, 1, true, true⟩
  let authority : Option Routing.Authority := some ⟨sourceId, none⟩
  let eligible := [true, true]
  let ready := Publication.admitsPublication true true
  let admissions := Json.mkObj ([
    ("ready", ready placement (some prepared) authority eligible),
    ("unknown", ready none none authority eligible),
    ("target", ready (some ⟨1, false⟩) (some { prepared with sourceReady := false })
      (some ⟨targetId, some routedTenant⟩) eligible),
    ("nonlogical", Publication.admitsPublication true false placement (some prepared) authority eligible),
    ("identity", ready placement (some prepared) authority [true, false]),
    ("wrong_authority", ready placement (some prepared) (some ⟨targetId, none⟩) eligible),
    ("dedicated_authority", ready placement (some prepared) (some ⟨sourceId, some routedTenant⟩) eligible),
    ("legacy", ready placement (some { prepared with verifyLocalCopy := false }) authority eligible),
    ("fenced", ready (some ⟨2, false⟩) (some { prepared with sourceReady := false }) authority eligible)
    ].map fun (name, allowed) => (name, toJson allowed))
  let rowSelection := Json.mkObj [
    ("planned", toJson (Publication.selectsTenantRow routedTenant routedTenant)),
    ("neighbor", toJson (Publication.selectsTenantRow routedTenant neighborTenant))]
  let bigintMax := 9223372036854775807
  let sequences := Json.mkObj [
    ("public", toJson (AuditSequence.restartValue true false 1 1 bigintMax)),
    ("vault", toJson (AuditSequence.restartValue true true 22 4099 bigintMax)),
    ("exhausted", toJson (AuditSequence.restartValue true true 1 bigintMax bigintMax)),
    ("incompatible", toJson (AuditSequence.restartValue false false 1 1 bigintMax))]
  IO.println (Json.mkObj [("admission", admissions), ("rows", rowSelection), ("sequences", sequences)]).compress

end StampGenerationOracle
