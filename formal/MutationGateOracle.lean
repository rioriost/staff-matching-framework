import Lean.Data.Json
import StaffMatchingSpec.MutationGate

namespace MutationGateOracle

open Lean StaffMatchingSpec.MutationGate

private def cases : List MutationObservation :=
  let exact : MutationObservation := {
    commit_matches := true, baseline_success := true, inventory_consistent := true,
    unique_mutants := true, caught := 9, missed := 1, timeout := 0, unviable := 0
  }
  [
    exact,
    -- 89/99 would meet the threshold if the score were rounded.
    { exact with caught := 89, missed := 10 },
    { exact with caught := 0, missed := 0 },
    { exact with caught := 0, missed := 0, unviable := 5 },
    { exact with timeout := 1 },
    { exact with missed := 0, timeout := 1 },
    { exact with unviable := 5 },
    { exact with caught := 1, missed := 0 },
    { exact with caught := 0, missed := 0, timeout := 1 },
    { exact with commit_matches := false },
    { exact with baseline_success := false },
    { exact with inventory_consistent := false },
    { exact with unique_mutants := false }
  ]

def json : Json :=
  toJson (cases.map fun o => Json.mkObj [
    ("commit_matches", toJson o.commit_matches), ("baseline_success", toJson o.baseline_success),
    ("inventory_consistent", toJson o.inventory_consistent), ("unique_mutants", toJson o.unique_mutants),
    ("caught", toJson o.caught), ("missed", toJson o.missed), ("timeout", toJson o.timeout),
    ("unviable", toJson o.unviable), ("allowed", toJson (mutationPasses o))])

def main : IO Unit :=
  IO.println json.compress

end MutationGateOracle
