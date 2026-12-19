import StaffMatchingSpec.AllocationCertificate
import Lean.Data.Json

namespace AllocationCertificateOracle

open Lean (Json toJson)
open StaffMatchingSpec.AllocationCertificate

structure Component where
  staff : Array Nat
  jobs : Array Nat
  caps : Array Nat
  edges : Array (Nat × Nat × Int)

structure Witness where
  value : Nat
  flow : Array Int
  cut : Array Bool
  potential : Array Int

private def vertexCount (c : Component) : Nat := c.staff.size + c.jobs.size + 2
private def edgeCount (c : Component) : Nat := c.staff.size + c.edges.size + c.jobs.size
private def sink (c : Component) : Nat := vertexCount c - 1
private def job (c : Component) (j : Nat) : Nat := 1 + c.staff.size + j

private def vertex (c : Component) (i : Nat) : Fin (vertexCount c) :=
  ⟨i % vertexCount c, Nat.mod_lt _ (by unfold vertexCount; omega)⟩

private def shift (c : Component) : Int :=
  c.edges.foldl (fun bound (_, _, cost) => max bound (-cost)) 20000

private def graph (c : Component) : Graph (vertexCount c) (edgeCount c) :=
  let arcs : Array (Nat × Nat × Nat × Int) :=
    ((List.range c.staff.size).map (fun s => (0, s + 1, 1, 0))).toArray ++
    (c.edges.map fun (s, j, cost) => (s + 1, job c j, 1, shift c + cost)) ++
    ((List.range c.jobs.size).map fun j => (job c j, sink c, c.caps[j]!, 0)).toArray
  { tail := fun e => vertex c (arcs[e.val]!).1
    head := fun e => vertex c (arcs[e.val]!).2.1
    capacity := fun e => (arcs[e.val]!).2.2.1
    cost := fun e => (arcs[e.val]!).2.2.2 }

private def validComponent (c : Component) : Bool :=
  c.caps.size == c.jobs.size &&
  c.edges.all (fun (s, j, _) => s < c.staff.size && j < c.jobs.size)

private def expected (c : Component) (w : Witness) : Json :=
  if validComponent c && w.flow.size == edgeCount c &&
    w.cut.size == vertexCount c && w.potential.size == vertexCount c &&
    checkCertificate (graph c) (vertex c 0) (vertex c (sink c)) w.value
      (fun e => w.flow[e.val]!) (fun v => w.cut[v.val]!) (fun v => w.potential[v.val]!)
  then
    let selected := (c.edges.toList.enum.filterMap fun (i, (s, j, cost)) =>
      if w.flow[c.staff.size + i]! == 1 then some (s, (c.staff[s]!, c.jobs[j]!, -cost))
      else none).mergeSort (fun a b => a.1 ≤ b.1)
    let pairs := selected.map (fun (_, (s, j, score)) => Json.arr #[toJson s, toJson j, toJson score])
    let utility := selected.foldl (fun n (_, (_, _, score)) => n + score) (0 : Int)
    Json.mkObj [("pairs", toJson pairs), ("utility", toJson utility)]
  else Json.null

private def rerouted : Component :=
  ⟨#[17, 3], #[81, 8], #[1, 1], #[(0, 0, -9500), (0, 1, -9200), (1, 0, -9000), (1, 1, -4000)]⟩

private def exact : Witness :=
  ⟨2, #[1, 1, 0, 1, 1, 0, 1, 1], #[true, false, false, false, false, false],
    #[0, 500, 0, 11000, 11300, 11300]⟩

private def extremeNeutral : Witness := ⟨1, #[1, 1, 1], #[true, false, false, false],
  #[0, 0, 9223372036854795807, 9223372036854795807]⟩

private def vectors : List (String × Component × Witness) :=
  [("optimal-rerouting", rerouted, exact),
   ("feasible-smaller-flow", rerouted,
     {exact with value := 1, flow := #[1, 0, 1, 0, 0, 0, 1, 0]}),
   ("feasible-worse-utility", rerouted, {exact with flow := #[1, 1, 1, 0, 0, 1, 1, 1]}),
   ("bad-conservation", rerouted, {exact with flow := exact.flow.set! 7 0}),
   ("over-capacity", rerouted, {exact with flow := exact.flow.set! 0 2}),
   ("wrong-value", rerouted, {exact with value := 3}),
   ("sink-in-cut", rerouted, {exact with cut := exact.cut.set! 5 true}),
   ("cut-misses-reverse-residual", rerouted, {exact with cut := exact.cut.set! 4 true}),
   ("negative-forward-residual-cost", rerouted, {exact with potential := exact.potential.set! 3 11001}),
   ("negative-reverse-residual-cost", rerouted, {exact with potential := exact.potential.set! 4 11299}),
   ("changed-original-cost", {rerouted with edges := rerouted.edges.set! 0 (0, 0, -10000)}, exact),
   ("changed-original-capacity", {rerouted with caps := rerouted.caps.set! 1 0}, exact),
   ("missing-flow-entry", rerouted, {exact with flow := exact.flow.pop}),
   ("extra-potential-entry", rerouted, {exact with potential := exact.potential.push 0}),
   ("signed-extreme-utility", ⟨#[4], #[9], #[2], #[(0, 0, 9223372036854775807)]⟩, extremeNeutral),
   ("parallel-arcs-and-large-shift",
     ⟨#[4], #[9], #[1], #[(0, 0, 9223372036854775807), (0, 0, -9223372036854775807)]⟩,
     ⟨1, #[1, 0, 1, 1], #[true, false, false, false], #[0, 0, 0, 0]⟩),
   ("zero-capacity-no-assignment", ⟨#[4], #[9], #[0], #[(0, 0, -1)]⟩,
     ⟨0, #[0, 0, 0], #[true, true, true, false], #[0, 0, 0, 0]⟩)]

private def vectorJson (name : String) (c : Component) (w : Witness) : Json :=
  Json.mkObj [("case", toJson name),
    ("component", Json.mkObj [("component_id", toJson (0 : Nat)),
      ("global_staff_indices", toJson c.staff), ("global_job_indices", toJson c.jobs),
      ("local_job_caps", toJson c.caps),
      ("local_edges", toJson (c.edges.map fun (s, j, cost) => Json.arr #[toJson s, toJson j, toJson cost]))]),
    ("witness", Json.mkObj [("value", toJson w.value), ("flow", toJson w.flow),
      ("source_side", toJson w.cut), ("potential", toJson w.potential)]),
    ("expected", expected c w)]

def data : Json :=
  Json.mkObj [("schema_version", toJson (1 : Nat)), ("case_count", toJson vectors.length),
    ("cases", toJson (vectors.map fun (name, c, w) => vectorJson name c w))]

end AllocationCertificateOracle
