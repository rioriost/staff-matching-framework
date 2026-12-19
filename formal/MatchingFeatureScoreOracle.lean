import StaffMatchingSpec.MatchingFeatureScore
import Lean.Data.Json

namespace MatchingFeatureScoreOracle

open StaffMatchingSpec.MatchingFeatureScore
open Lean (Json toJson)

private def unit : Int := 1000000000000000
private def percent (x : Int) : Int := x * (unit / 100)
private def axes (a : Axes) : List Int := [a.skill, a.graph, a.commute, a.tariff, a.retention]
private def equalWeights : Axes := ⟨1500, 1500, 1500, 1500, 1500⟩
private def unitVector : List Int := [1, 0, 0, 0, 0, 0, 0, 0]
private def zeroVector : List Int := List.replicate 8 0
private def demo : DemoInput :=
  ⟨unitVector, unitVector, ["ISCO-2512"], "ISCO-2512", ["Azure Architect"], ["Azure"],
    [], "client", none, 1500, 1500, 2000, percent 90⟩

private def demoCases : List (String × DemoInput) :=
  let tariffInputs : List (Int × Int × Int) :=
    [(-1, 1500, 1500), (0, 1500, 1500), (1, 1500, 1500), (2000, 1200, 1200),
     (2000, 1201, 1201), (2000, 1699, 1699), (2000, 1700, 1700), (2000, 1701, 1701),
     (2000, 1500, 2371), (2000, 1500, 2370), (2000, 1500, 2369),
     (2000, 1500, 1201), (2000, 1500, 1200), (2000, 1500, 1199),
     (2147483647, -2147483648, 2147483647), (2147483647, 2147483647, -2147483648)]
  [("baseline", demo),
   ("zero-staff", { demo with staffEmbedding := zeroVector }),
   ("zero-job", { demo with jobEmbedding := zeroVector }),
   ("zero-both-no-occupation", { demo with
      staffEmbedding := zeroVector, jobEmbedding := zeroVector,
      staffIsco := ["ISCO-2513"] }),
   ("orthogonal", { demo with staffEmbedding := [0, 1, 0, 0, 0, 0, 0, 0] }),
   ("opposite-match", { demo with staffEmbedding := [-1, 0, 0, 0, 0, 0, 0, 0] }),
   ("opposite-no-match", { demo with
      staffEmbedding := [-1, 0, 0, 0, 0, 0, 0, 0],
      staffIsco := [] }),
   ("diagonal", { demo with staffEmbedding := [1, 1, 0, 0, 0, 0, 0, 0] }),
   ("rescaled-pythagorean", { demo with
      staffEmbedding := [6, 8, 0, 0, 0, 0, 0, 0],
      jobEmbedding := [3, 0, 0, 0, 0, 0, 0, 0], staffIsco := ["ISCO-2512-other"] }),
   ("uses-last-coordinate", { demo with
      staffEmbedding := [1, 0, 0, 0, 0, 0, 0, 1],
      jobEmbedding := [0, 0, 0, 0, 0, 0, 0, 1] }),
   ("empty-credentials", { demo with required := [] }),
   ("empty-credentials-repeat", { demo with required := [], priorClients := ["other", "client"] }),
   ("partial-substrings", { demo with
      required := ["Azure", "Rust", "Architect"],
      held := ["AWS Architect", "Certified Azure"] }),
   ("no-credential-match", { demo with
      required := ["azure", "Rust"],
      priorClients := ["client-child"] }),
   ("duplicate-required-and-held", { demo with
      required := ["資格", "資格", "Rust"],
      held := ["保有資格", "保有資格"] }),
   ("empty-required-string", { demo with required := [""], priorClients := ["client"] }),
   ("empty-held", { demo with held := [], priorClients := ["client"] }),
   ("all-required-repeat", { demo with required := ["Azure", "Architect"], priorClients := ["client"] }),
   ("wrong-occupation", { demo with staffIsco := ["isco-2512"] })] ++
  ([-unit, 0, percent 44, percent 45, percent 46, 14 * unit, 38 * unit, 38 * unit + percent 25,
    39 * unit, 45 * unit, 100 * unit] : List Int).map (fun d =>
      (s!"distance-{d}", { demo with distance := some d })) ++
  tariffInputs.enum.map (fun (i, (charge, pay, desired)) =>
      (s!"tariff-{i}", { demo with charge, pay, desired })) ++
  ([-100, 0, 1, 25, 50, 99, 100, 110, 200] : List Int).map (fun r =>
    (s!"retention-{r}", { demo with
      retention := percent r, distance := some (60 * unit),
      staffEmbedding := [-1, 0, 0, 0, 0, 0, 0, 0], staffIsco := [] }))

private def demoInputJson (x : DemoInput) : Json :=
  Json.mkObj [
    ("staff_embedding", toJson x.staffEmbedding), ("job_embedding", toJson x.jobEmbedding),
    ("staff_isco", toJson x.staffIsco), ("job_isco", toJson x.jobIsco), ("held", toJson x.held),
    ("required", toJson x.required), ("prior_clients", toJson x.priorClients), ("client", toJson x.client),
    ("distance", toJson x.distance), ("pay", toJson x.pay), ("desired", toJson x.desired),
    ("charge", toJson x.charge), ("retention", toJson x.retention)]

private def demoVector (name : String) (x : DemoInput) : Json :=
  Json.mkObj [("case", toJson name), ("input", demoInputJson x),
    ("expected", toJson (axes (demoFeatureAxes x)))]

private def weightCases : List (String × Axes × Axes) :=
  let distinct : Axes := ⟨percent 5, percent 30, percent 50, percent 80, percent 95⟩
  let one : Axes := ⟨unit, unit, unit, unit, unit⟩
  let zero : Axes := ⟨0, 0, 0, 0, 0⟩
  [("all-weights-zero", zero, distinct),
   ("default", equalWeights, distinct),
   ("only-skill", ⟨500, 0, 0, 0, 0⟩, distinct),
   ("only-graph", ⟨0, 500, 0, 0, 0⟩, distinct),
   ("only-commute", ⟨0, 0, 500, 0, 0⟩, distinct),
   ("only-tariff", ⟨0, 0, 0, 500, 0⟩, distinct),
   ("only-retention", ⟨0, 0, 0, 0, 500⟩, distinct),
   ("scale-original", ⟨500, 750, 1000, 1250, 1500⟩, distinct),
   ("scale-double", ⟨1000, 1500, 2000, 2500, 3000⟩, distinct),
   ("uint-max", ⟨4294967295, 0, 1, 4294967294, 1⟩, distinct),
   ("all-features-zero", equalWeights, zero),
   ("all-features-one", equalWeights, one),
   ("aggregate-upper-clamp", equalWeights, ⟨3 * unit, unit, unit, unit, unit⟩),
   ("aggregate-lower-clamp", equalWeights, ⟨-3 * unit, 0, unit, 0, 0⟩),
   ("not-clamped-per-feature", equalWeights, ⟨-unit, 2 * unit, unit, percent 40, percent 60⟩)]

private def weightVector (name : String) (w a : Axes) : Json :=
  Json.mkObj [("case", toJson name), ("weights", toJson (axes w)), ("features", toJson (axes a)),
    ("expected", toJson (demoWeightedScore w a))]

private def compositionCases : List (String × DemoInput × Axes × String × Nat × Int) :=
  let low := { demo with
    staffIsco := [], staffEmbedding := [-1, 0, 0, 0, 0, 0, 0, 0],
    required := ["Rust"], held := [], distance := some (100 * unit), retention := 0 }
  let skillOnly : Axes := ⟨3000, 0, 0, 0, 0⟩
  [("unknown-feedback", demo, equalWeights, "UNKNOWN", 0, 0),
   ("accept-plugin-upper-clamp", demo, ⟨3000, 500, 500, 500, 500⟩, "ACCEPT", 1, 950),
   ("modify-plugin", demo, ⟨3000, 500, 500, 500, 500⟩, "MODIFY", 1, 950),
   ("reject-no-plugin", demo, equalWeights, "REJECT", 0, 0),
   ("negative-clamp-then-plugin", low, skillOnly, "REJECT", 1, 150),
   ("combined-plugin-cap", demo, ⟨500, 3000, 500, 500, 500⟩, "REJECT", 2, 1900),
   ("personalized-upper-clamp", demo, skillOnly, "ACCEPT", 0, 0),
   ("zero-weights", low, ⟨0, 0, 0, 0, 0⟩, "ACCEPT", 0, 0)]

private def compositionVector (name : String) (x : DemoInput) (w : Axes) (verdict : String)
    (plugins : Nat) (pluginDeltaBp : Int) : Json :=
  let a := demoFeatureAxes x
  let base := demoWeightedScore equalWeights a
  let weighted := demoWeightedScore w a
  let personalized := demoPersonalizedScore weighted verdict
  let final := demoFinalScore personalized pluginDeltaBp
  Json.mkObj [("case", toJson name), ("input", demoInputJson x), ("weights", toJson (axes w)),
    ("verdict", toJson verdict), ("plugins", toJson plugins),
    ("base_milli", toJson (demoRoundedScore 3 base)),
    ("plugin_delta_bp", toJson (max (-1500) (min 1500 pluginDeltaBp))),
    ("personalized_milli", toJson (demoRoundedScore 3 personalized)),
    ("final_milli", toJson (demoRoundedScore 3 final)),
    ("allocation_bp", toJson (demoAllocationUtilityBp weighted pluginDeltaBp false)),
    ("pinned_allocation_bp", toJson (demoAllocationUtilityBp weighted pluginDeltaBp true))]

private def componentUnit : Int := 10 ^ 100
private def emb (components : List Int) : ProductionEmbedding := ⟨true, components.map some⟩
private def invalidEmb : ProductionEmbedding := ⟨false, []⟩
private def e0 : ProductionEmbedding := emb [componentUnit, 0]
private def e1 : ProductionEmbedding := emb [0, componentUnit]
private def eAngle : ProductionEmbedding := emb [3 * componentUnit / 5, 4 * componentUnit / 5]

private def cosineCases : List (String × Option String × Option String × ProductionEmbedding × ProductionEmbedding) :=
  [("same", some "{1,0}", some "{1,0}", e0, e0),
   ("right-angle", some "{1,0}", some "{0,1}", e0, e1),
   ("oblique", some "{1,0}", some "{0.6,0.8}", e0, eAngle),
   ("reverse-negative", some "{1,0}", some "{-0.6,0.8}", e0, emb [-3 * componentUnit / 5, 4 * componentUnit / 5]),
   ("rescaled", some "{0.25,0}", some "{0.3,0.4}", emb [componentUnit / 4, 0],
    emb [3 * componentUnit / 10, 4 * componentUnit / 10]),
   ("missing", none, some "{1,0}", invalidEmb, e0),
   ("empty", some "{}", some "{}", invalidEmb, invalidEmb),
   ("wrong-length", some "{1,0}", some "{1,0,0}", e0, emb [componentUnit, 0, 0]),
   ("zero-norm", some "{0,0}", some "{1,0}", emb [0, 0], e0),
   ("multidimensional", some "{{1,0},{1,0}}", some "{1,0,1,0}",
     ⟨false, [some componentUnit, some 0, some componentUnit, some 0]⟩, emb [componentUnit, 0, componentUnit, 0]),
   ("zero-based", some "[0:1]={1,0}", some "{1,0}", { e0 with shape := false }, e0),
   ("null-component", some "{1,NULL}", some "{1,0}", ⟨true, [some componentUnit, none]⟩, e0),
   ("nan", some "{NaN,0}", some "{1,0}", ⟨true, [none, some 0]⟩, e0),
   ("infinity", some "{1,0}", some "{-Infinity,0}", e0, ⟨true, [none, some 0]⟩),
   ("min-magnitude", some "{1e-100,0}", some "{1e-100,0}", emb [1, 0], emb [1, 0]),
   ("below-min-magnitude", some "{1e-101,1}", some "{1,0}", ⟨true, [none, some componentUnit]⟩, e0),
   ("above-max-magnitude", some "{1.01,0}", some "{1,0}", emb [101 * componentUnit / 100, 0], e0),
   ("max-dimension", some ("{" ++ String.intercalate "," (List.replicate 4096 "1") ++ "}"),
    some ("{" ++ String.intercalate "," (List.replicate 4096 "1") ++ "}"),
    emb (List.replicate 4096 componentUnit), emb (List.replicate 4096 componentUnit)),
   ("oversized", some ("{" ++ String.intercalate "," (List.replicate 4097 "1") ++ "}"),
    some ("{" ++ String.intercalate "," (List.replicate 4097 "1") ++ "}"),
    emb (List.replicate 4097 componentUnit), emb (List.replicate 4097 componentUnit))]

private def graphCases : List (String × List String × List String) :=
  [("default", [], []), ("floor", ["Q"], []), ("literal-not-substring", ["Q"], ["cert-Q"]),
   ("case-sensitive", ["Q"], ["q"]), ("partial", ["Q", "R", "S"], ["S"]),
   ("duplicate-required", ["Q", "Q", "R"], ["Q"]),
   ("duplicate-held", ["Q", "R"], ["R", "R"]),
   ("full", ["Q", "Q", "R"], ["Q", "R", "S"])]

private structure Staff where
  id : Nat
  embedding : Option (List String)
  model : ProductionEmbedding
  hits : Int
  travel : Nat
  walk : Nat
  commuteCap : Int
  transfers : Nat
  held : List String := ["Q"]

private def staffCases : List Staff :=
  [⟨0, some ["1", "0"], e0, 0, 0, 0, 120, 0, ["Q"]⟩,
   ⟨1, some ["0.6", "0.8"], eAngle, 2, 87, 2, 120, 3, ["Q"]⟩,
   ⟨2, some ["0.6", "-0.8"], emb [3 * componentUnit / 5, -4 * componentUnit / 5], 1, 86, 4, 90, 4, ["Q"]⟩,
   ⟨3, none, invalidEmb, 3, 90, 1, 120, 5, ["Q"]⟩,
   ⟨4, some ["0", "0"], emb [0, 0], 0, 32000, 767, 32767, 32767, []⟩,
   ⟨5, some ["-1", "0"], emb [-componentUnit, 0], 1, 40, 5, 120, 2, ["Q"]⟩,
   ⟨6, none, invalidEmb, 0, 32767, 1, 32767, 0, ["Q"]⟩,
   ⟨7, none, invalidEmb, 0, 32767, 32767, 32767, 0, ["Q"]⟩,
   ⟨8, none, invalidEmb, 0, 90, 1, 90, 0, ["Q"]⟩,
   ⟨9, none, invalidEmb, 0, 0, 0, -1, 0, ["Q"]⟩]

private def commuteMinutes (s : Staff) : Option Nat :=
  productionCommuteMinutes s.travel s.walk s.commuteCap

private def staffJson (s : Staff) : Json :=
  Json.mkObj [("staff_id", toJson s.id), ("embedding", toJson s.embedding), ("hits", toJson s.hits),
    ("travel_minutes", toJson s.travel), ("walk_minutes", toJson s.walk), ("commute_cap", toJson s.commuteCap),
    ("expected_commute_minutes", toJson (commuteMinutes s)),
    ("transfers", toJson s.transfers), ("held", toJson s.held)]

private def orderVector (id : Nat) (embedding : List String) (model : ProductionEmbedding)
    (required : List String) : Json :=
  let eligible := staffCases.filterMap fun s =>
    if required.all s.held.contains then (commuteMinutes s).map (fun minutes => (s, minutes)) else none
  let vectorScore := fun s : Staff => productionCosine s.model model
  let vectorScores := eligible.map (vectorScore ∘ Prod.fst)
  let lexicalScores := eligible.map (·.1.hits)
  let ranked := eligible.map fun (s, minutes) =>
    let vec := vectorScore s
    let lex := s.hits * unit / 10
    let rrf := productionRrf (productionRank vec vectorScores) (productionRank s.hits lexicalScores)
    let graph := productionGraph required s.held
    (s.id, productionTopKScore rrf graph, Json.mkObj [
      ("staff_id", toJson s.id), ("rrf", toJson rrf), ("graph", toJson graph),
      ("features", toJson [vec, lex, graph, productionRouteAxis 90 minutes, productionRouteAxis 4 s.transfers]),
      ("utility_bp", toJson (productionUtilityBp rrf graph))])
  let topK := [0, 1, 2, 3, 6].map fun k : Nat =>
    let scores := ranked.map (·.2.1)
    let allowed := ranked.filterMap fun (staffId, score, _) =>
      if productionRank score scores ≤ k then some staffId else none
    let required := ranked.filterMap fun (staffId, score, _) =>
      if scores.countP (fun other => decide (score ≤ other)) ≤ k then some staffId else none
    Json.mkObj [("k", toJson k), ("size", toJson (min k ranked.length)), ("allowed", toJson allowed),
      ("required", toJson required)]
  Json.mkObj [("order_id", toJson id), ("embedding", toJson embedding), ("required", toJson required),
    ("edges", toJson (ranked.map (·.2.2))), ("top_k", toJson topK)]

def json : Json :=
  Json.mkObj [("schema_version", toJson (2 : Nat)), ("scale", toJson unit),
    ("demo", Json.mkObj [
      ("features", toJson (demoCases.map fun (name, x) => demoVector name x)),
      ("weights", toJson (weightCases.map fun (name, w, a) => weightVector name w a)),
      ("composition", toJson (compositionCases.map fun (name, x, w, verdict, n, bp) =>
        compositionVector name x w verdict n bp))]),
    ("production", Json.mkObj [
      ("cosines", toJson (cosineCases.map fun (name, a, b, ma, mb) => Json.mkObj [
        ("case", toJson name), ("a", toJson a), ("b", toJson b), ("expected", toJson (productionCosine ma mb))])),
      ("graphs", toJson (graphCases.map fun (name, req, held) => Json.mkObj [
        ("case", toJson name), ("required", toJson req), ("held", toJson held),
        ("expected", toJson (productionGraph req held))])),
      ("staff", toJson (staffCases.map staffJson)),
      ("orders", toJson [orderVector 0 ["1", "0"] e0 [], orderVector 1 ["0", "1"] e1 ["Q"]])])]

def main : IO Unit := IO.println json.compress

end MatchingFeatureScoreOracle
