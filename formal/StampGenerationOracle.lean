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

end StampGenerationOracle
