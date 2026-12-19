import StaffMatchingSpec.GovernanceTags
import Lean.Data.Json

namespace GovernanceTagOracle

open StaffMatchingSpec StaffMatchingSpec.GovernanceTags
open Lean (Json toJson)

private def modes : List (IsolationMode × String) :=
  [(.SharedPoolRls, "SharedPoolRls"), (.DeploymentStamp, "DeploymentStamp")]

private def slugs : List String :=
  ["", "tokyo-staffing", "SecurityControl", "派遣-東京", "line\nbreak \"quoted\""]

def json : Json :=
  Json.arr <| (modes.flatMap fun (mode, modeName) =>
    slugs.map fun slug =>
      let tags := (mandatoryAzureTags slug mode).mergeSort (fun a b => a.1 ≤ b.1)
      Json.arr #[toJson slug, toJson modeName, toJson tags]).toArray

end GovernanceTagOracle
