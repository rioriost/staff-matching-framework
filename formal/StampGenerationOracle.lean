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
   ("verified", [.beginFence, .commitFence, .exportReceipt, .verifyCopy]),
   ("target_aborted", [.beginFence, .commitFence, .exportReceipt, .verifyCopy,
      .beginActivation, .restartFromDurable]),
   ("target_committed", [.beginFence, .commitFence, .exportReceipt, .verifyCopy,
      .beginActivation, .commitActivation]),
   ("restarted", [.beginFence, .commitFence, .exportReceipt, .verifyCopy,
      .beginActivation, .commitActivation, .restartFromDurable])]

def mainCutover : IO Unit := do
  let mut cases := []
  for (name, events) in cutoverScenarios do
    let some state := events.foldlM CrossDatabase.advance {} |
      throw (IO.userError s!"Invalid cutover oracle trace: {name}")
    cases := cases ++ [Json.mkObj [
      ("case", toJson name), ("source_open", toJson (CrossDatabase.sourceOpen state)),
      ("target_open", toJson (CrossDatabase.targetOpen state))]]
  IO.println (toJson cases).compress

end StampGenerationOracle
