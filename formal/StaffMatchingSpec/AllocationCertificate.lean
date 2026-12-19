namespace StaffMatchingSpec.AllocationCertificate

set_option autoImplicit false

/-- Vertices and original directed arcs have separate dense IDs; parallel arcs and loops are
    allowed. Capacities are natural numbers, while costs and intermediate arithmetic are exact. -/
structure Graph (vertexCount edgeCount : Nat) where
  tail : Fin edgeCount → Fin vertexCount
  head : Fin edgeCount → Fin vertexCount
  capacity : Fin edgeCount → Nat
  cost : Fin edgeCount → Int

abbrev Flow (edgeCount : Nat) := Fin edgeCount → Int

def sumFin : {n : Nat} → (Fin n → Int) → Int
  | 0, _ => 0
  | _ + 1, f => f 0 + sumFin (fun i => f i.succ)

private theorem sumFin_succ {n : Nat} (f : Fin (n + 1) → Int) :
    sumFin f = f 0 + sumFin (fun i => f i.succ) := rfl

private theorem sumFin_empty (f : Fin 0 → Int) : sumFin f = 0 := rfl

private theorem sumFin_zero (n : Nat) : sumFin (fun _ : Fin n => 0) = 0 := by
  induction n with
  | zero => rfl
  | succ n ih => simp [sumFin_succ, ih]

private theorem sumFin_add {n : Nat} (f g : Fin n → Int) :
    sumFin (fun i => f i + g i) = sumFin f + sumFin g := by
  induction n with
  | zero => rfl
  | succ n ih =>
    simp only [sumFin_succ, ih]
    omega

private theorem sumFin_sub {n : Nat} (f g : Fin n → Int) :
    sumFin (fun i => f i - g i) = sumFin f - sumFin g := by
  induction n with
  | zero => rfl
  | succ n ih =>
    simp only [sumFin_succ, ih]
    omega

private theorem sumFin_mul_left {n : Nat} (a : Int) (f : Fin n → Int) :
    sumFin (fun i => a * f i) = a * sumFin f := by
  induction n with
  | zero => simp [sumFin_empty]
  | succ n ih => simp only [sumFin_succ, ih, Int.mul_add]

private theorem sumFin_mul_right {n : Nat} (f : Fin n → Int) (a : Int) :
    sumFin (fun i => f i * a) = sumFin f * a := by
  induction n with
  | zero => simp [sumFin_empty]
  | succ n ih => simp only [sumFin_succ, ih, Int.add_mul]

private theorem sumFin_le_sumFin {n : Nat} (f g : Fin n → Int) (h : ∀ i, f i ≤ g i) :
    sumFin f ≤ sumFin g := by
  induction n with
  | zero => exact Int.le_refl 0
  | succ n ih => exact Int.add_le_add (h 0) (ih _ _ (fun i => h i.succ))

private theorem sumFin_swap {n m : Nat} (f : Fin n → Fin m → Int) :
    sumFin (fun i => sumFin (f i)) = sumFin (fun j => sumFin (fun i => f i j)) := by
  induction n with
  | zero => simp only [sumFin_empty, sumFin_zero]
  | succ n ih => simp only [sumFin_succ, ih, sumFin_add]

private theorem sumFin_point {n : Nat} (pivot : Fin n) (f : Fin n → Int) :
    sumFin (fun i => if i = pivot then f i else 0) = f pivot := by
  induction n with
  | zero => exact Fin.elim0 pivot
  | succ n ih =>
    refine Fin.cases ?_ (fun i => ?_) pivot
    · simp [sumFin_succ, Fin.succ_ne_zero, sumFin_zero]
    · simp [sumFin_succ, Ne.symm (Fin.succ_ne_zero i), Fin.succ_inj, ih i]

private theorem weighted_point {n : Nat} (weight : Fin n → Int) (pivot : Fin n) (amount : Int) :
    sumFin (fun v => weight v * (if v = pivot then amount else 0)) = weight pivot * amount := by
  have h : (fun v => weight v * (if v = pivot then amount else 0)) =
      (fun v => if v = pivot then weight v * amount else 0) := by
    funext v
    split <;> simp
  rw [h, sumFin_point]

variable {vertexCount edgeCount : Nat}

def incidence (graph : Graph vertexCount edgeCount) (edge : Fin edgeCount)
    (vertex : Fin vertexCount) : Int :=
  (if vertex = graph.tail edge then 1 else 0) - (if vertex = graph.head edge then 1 else 0)

/-- Net outgoing flow; a loop contributes zero even when its flow is positive. -/
def balance (graph : Graph vertexCount edgeCount) (flow : Flow edgeCount)
    (vertex : Fin vertexCount) : Int :=
  sumFin (fun edge => incidence graph edge vertex * flow edge)

private def terminalBalance (source sink : Fin vertexCount) (value : Nat) (vertex : Fin vertexCount) :
    Int :=
  (if vertex = source then (value : Int) else 0) -
    (if vertex = sink then (value : Int) else 0)

def WithinCapacity (graph : Graph vertexCount edgeCount) (flow : Flow edgeCount) : Prop :=
  ∀ edge, 0 ≤ flow edge ∧ flow edge ≤ (graph.capacity edge : Int)

structure Feasible (graph : Graph vertexCount edgeCount) (source sink : Fin vertexCount)
    (value : Nat) (flow : Flow edgeCount) : Prop where
  terminals_distinct : source ≠ sink
  within_capacity : WithinCapacity graph flow
  conservation : ∀ vertex, balance graph flow vertex = terminalBalance source sink value vertex

theorem weighted_incidence (graph : Graph vertexCount edgeCount)
    (weight : Fin vertexCount → Int) (edge : Fin edgeCount) :
    sumFin (fun vertex => weight vertex * incidence graph edge vertex) =
      weight (graph.tail edge) - weight (graph.head edge) := by
  simp only [incidence, Int.mul_sub, sumFin_sub, weighted_point, Int.mul_one]

/-- Summation by parts on the directed graph, valid for any vertex weights and edge flows. -/
theorem weighted_balance_eq_incidence_sum (graph : Graph vertexCount edgeCount)
    (flow : Flow edgeCount) (weight : Fin vertexCount → Int) :
    sumFin (fun vertex => weight vertex * balance graph flow vertex) =
      sumFin (fun edge => (weight (graph.tail edge) - weight (graph.head edge)) * flow edge) := by
  calc
    _ = sumFin (fun vertex => sumFin (fun edge =>
        weight vertex * (incidence graph edge vertex * flow edge))) := by
      simp only [balance, sumFin_mul_left]
    _ = sumFin (fun edge => sumFin (fun vertex =>
        weight vertex * (incidence graph edge vertex * flow edge))) := sumFin_swap _
    _ = sumFin (fun edge =>
        (sumFin (fun vertex => weight vertex * incidence graph edge vertex)) * flow edge) := by
      simp only [← Int.mul_assoc, sumFin_mul_right]
    _ = _ := by simp only [weighted_incidence]

private theorem weighted_terminal_balance (source sink : Fin vertexCount) (value : Nat)
    (weight : Fin vertexCount → Int) :
    sumFin (fun vertex => weight vertex * terminalBalance source sink value vertex) =
      (weight source - weight sink) * (value : Int) := by
  simp only [terminalBalance, Int.mul_sub, sumFin_sub, weighted_point, Int.sub_mul]

private def cutWeight (inside : Fin vertexCount → Bool) (vertex : Fin vertexCount) : Int :=
  if inside vertex then 1 else 0

def cutNetFlow (graph : Graph vertexCount edgeCount) (flow : Flow edgeCount)
    (inside : Fin vertexCount → Bool) : Int :=
  sumFin (fun edge =>
    (cutWeight inside (graph.tail edge) - cutWeight inside (graph.head edge)) * flow edge)

def cutCapacity (graph : Graph vertexCount edgeCount) (inside : Fin vertexCount → Bool) : Int :=
  sumFin (fun edge =>
    if inside (graph.tail edge) && !inside (graph.head edge) then (graph.capacity edge : Int) else 0)

/-- No positive-capacity residual arc leaves the source side: outward original arcs are full
    and inward original arcs carry zero flow, so their reverse residual capacity is zero. -/
structure SaturatedResidualCut (graph : Graph vertexCount edgeCount)
    (source sink : Fin vertexCount) (flow : Flow edgeCount)
    (inside : Fin vertexCount → Bool) : Prop where
  source_inside : inside source = true
  sink_outside : inside sink = false
  forward_saturated : ∀ edge, inside (graph.tail edge) = true →
    inside (graph.head edge) = false → flow edge = (graph.capacity edge : Int)
  reverse_empty : ∀ edge, inside (graph.tail edge) = false →
    inside (graph.head edge) = true → flow edge = 0

theorem feasible_cut_net_eq_value {graph : Graph vertexCount edgeCount}
    {source sink : Fin vertexCount} {value : Nat} {flow : Flow edgeCount}
    (hf : Feasible graph source sink value flow) {inside : Fin vertexCount → Bool}
    (hSource : inside source = true) (hSink : inside sink = false) :
    cutNetFlow graph flow inside = (value : Int) := by
  calc
    _ = sumFin (fun vertex => cutWeight inside vertex * balance graph flow vertex) :=
      (weighted_balance_eq_incidence_sum graph flow (cutWeight inside)).symm
    _ = sumFin (fun vertex => cutWeight inside vertex * terminalBalance source sink value vertex) :=
      by simp only [hf.conservation]
    _ = _ := by rw [weighted_terminal_balance]; simp [cutWeight, hSource, hSink]

private theorem cut_net_le_capacity {graph : Graph vertexCount edgeCount}
    {flow : Flow edgeCount} (hf : WithinCapacity graph flow) (inside : Fin vertexCount → Bool) :
    cutNetFlow graph flow inside ≤ cutCapacity graph inside := by
  apply sumFin_le_sumFin
  intro edge
  obtain ⟨hnonneg, hcapacity⟩ := hf edge
  cases ht : inside (graph.tail edge) <;> cases hh : inside (graph.head edge) <;>
    simp [cutWeight, ht, hh, hcapacity, Int.neg_nonpos_of_nonneg hnonneg]

theorem saturated_residual_cut_value_eq_capacity {graph : Graph vertexCount edgeCount}
    {source sink : Fin vertexCount} {value : Nat} {flow : Flow edgeCount}
    (hf : Feasible graph source sink value flow) {inside : Fin vertexCount → Bool}
    (hc : SaturatedResidualCut graph source sink flow inside) :
    (value : Int) = cutCapacity graph inside := by
  rw [← feasible_cut_net_eq_value hf hc.source_inside hc.sink_outside]
  unfold cutNetFlow cutCapacity
  congr 1
  funext edge
  cases ht : inside (graph.tail edge) <;> cases hh : inside (graph.head edge) <;>
    simp [cutWeight, ht, hh, hc.reverse_empty, hc.forward_saturated]

/-- The certified value is maximal over all feasible flows on the same graph and terminals. -/
theorem saturated_cut_certifies_maximum_value {graph : Graph vertexCount edgeCount}
    {source sink : Fin vertexCount} {value otherValue : Nat} {flow other : Flow edgeCount}
    (hf : Feasible graph source sink value flow) (hg : Feasible graph source sink otherValue other)
    {inside : Fin vertexCount → Bool} (hc : SaturatedResidualCut graph source sink flow inside) :
    otherValue ≤ value := by
  apply Int.ofNat_le.mp
  rw [saturated_residual_cut_value_eq_capacity hf hc,
    ← feasible_cut_net_eq_value hg hc.source_inside hc.sink_outside]
  exact cut_net_le_capacity hg.within_capacity inside

def totalCost (graph : Graph vertexCount edgeCount) (flow : Flow edgeCount) : Int :=
  sumFin (fun edge => graph.cost edge * flow edge)

def reducedCost (graph : Graph vertexCount edgeCount) (potential : Fin vertexCount → Int)
    (edge : Fin edgeCount) : Int :=
  graph.cost edge + (potential (graph.tail edge) - potential (graph.head edge))

/-- Check both directions of each original arc, but only when the corresponding residual
    capacity is positive. A reverse residual arc has the negative of the forward reduced cost. -/
def NonnegativeResidualCosts (graph : Graph vertexCount edgeCount) (flow : Flow edgeCount)
    (potential : Fin vertexCount → Int) : Prop :=
  ∀ edge, (0 < (graph.capacity edge : Int) - flow edge → 0 ≤ reducedCost graph potential edge) ∧
    (0 < flow edge → 0 ≤ -reducedCost graph potential edge)

theorem reduced_cost_sum (graph : Graph vertexCount edgeCount) (flow : Flow edgeCount)
    (potential : Fin vertexCount → Int) :
    sumFin (fun edge => reducedCost graph potential edge * flow edge) =
      totalCost graph flow + sumFin (fun vertex => potential vertex * balance graph flow vertex) := by
  rw [weighted_balance_eq_incidence_sum]
  simp only [reducedCost, Int.add_mul, sumFin_add, totalCost]

/-- Potential terms cancel between equal-balance flows, so reducing costs does not change
    their ordering. Only the competitor's bounds are needed for the comparison inequality. -/
theorem residual_potential_certifies_minimum_cost_of_equal_balances
    {graph : Graph vertexCount edgeCount} {flow other : Flow edgeCount}
    {potential : Fin vertexCount → Int}
    (hg : WithinCapacity graph other) (hp : NonnegativeResidualCosts graph flow potential)
    (hb : ∀ vertex, balance graph flow vertex = balance graph other vertex) :
    totalCost graph flow ≤ totalCost graph other := by
  have hReduced : sumFin (fun edge => reducedCost graph potential edge * flow edge) ≤
      sumFin (fun edge => reducedCost graph potential edge * other edge) := by
    apply sumFin_le_sumFin
    intro edge
    obtain ⟨hnonneg, hcapacity⟩ := hg edge
    by_cases hInc : flow edge < other edge
    · have hResidual : 0 < (graph.capacity edge : Int) - flow edge := by omega
      exact Int.mul_le_mul_of_nonneg_left (Int.le_of_lt hInc) ((hp edge).1 hResidual)
    · by_cases hDec : other edge < flow edge
      · have hResidual : 0 < flow edge := by omega
        have hNonpos : reducedCost graph potential edge ≤ 0 := by
          have hReverse := (hp edge).2 hResidual
          omega
        exact Int.mul_le_mul_of_nonpos_left hNonpos (Int.le_of_lt hDec)
      · have hEq : flow edge = other edge := by omega
        simp only [hEq, Int.le_refl]
  rw [reduced_cost_sum graph flow potential, reduced_cost_sum graph other potential] at hReduced
  simp only [hb] at hReduced
  omega

/-- For feasible flows of the same value, conservation gives exactly equal balances. -/
theorem residual_potential_certifies_minimum_cost {graph : Graph vertexCount edgeCount}
    {source sink : Fin vertexCount} {value : Nat} {flow other : Flow edgeCount}
    (hf : Feasible graph source sink value flow) (hg : Feasible graph source sink value other)
    {potential : Fin vertexCount → Int} (hp : NonnegativeResidualCosts graph flow potential) :
    totalCost graph flow ≤ totalCost graph other :=
  residual_potential_certifies_minimum_cost_of_equal_balances hg.within_capacity hp
    (fun vertex => (hf.conservation vertex).trans (hg.conservation vertex).symm)

/-- Soundness contract for a checker that validates feasibility, a cut and a potential against
    the original arc list. This does not model certificate generation or fixed-width arithmetic. -/
theorem certificates_imply_lexicographic_optimality {graph : Graph vertexCount edgeCount}
    {source sink : Fin vertexCount} {value otherValue : Nat} {flow other : Flow edgeCount}
    (hf : Feasible graph source sink value flow) (hg : Feasible graph source sink otherValue other)
    {inside : Fin vertexCount → Bool} (hc : SaturatedResidualCut graph source sink flow inside)
    {potential : Fin vertexCount → Int} (hp : NonnegativeResidualCosts graph flow potential) :
    otherValue ≤ value ∧ (otherValue = value → totalCost graph flow ≤ totalCost graph other) := by
  refine ⟨saturated_cut_certifies_maximum_value hf hg hc, ?_⟩
  intro hEq
  subst otherValue
  exact residual_potential_certifies_minimum_cost hf hg hp

/-- Finite, executable checker against the original arcs. The endpoint, cut and potential
    types enforce exact vector lengths. The Rust checker rejects malformed lengths and
    arithmetic overflow rather than admitting an inexact integer comparison. -/
def checkCertificate (graph : Graph vertexCount edgeCount) (source sink : Fin vertexCount)
    (value : Nat) (flow : Flow edgeCount) (inside : Fin vertexCount → Bool)
    (potential : Fin vertexCount → Int) : Bool :=
  decide (source ≠ sink ∧ inside source = true ∧ inside sink = false) &&
  (List.finRange vertexCount).all (fun v =>
    decide (balance graph flow v = terminalBalance source sink value v)) &&
  (List.finRange edgeCount).all (fun e =>
    let f := flow e
    let c : Int := graph.capacity e
    let t := inside (graph.tail e)
    let h := inside (graph.head e)
    let r := reducedCost graph potential e
    decide (0 ≤ f ∧ f ≤ c ∧
      (t = true → h = false → f = c) ∧ (t = false → h = true → f = 0) ∧
      (f < c → 0 ≤ r) ∧ (0 < f → r ≤ 0)))

private theorem mem_finRange {n : Nat} (i : Fin n) : i ∈ List.finRange n := by
  induction n with
  | zero => exact Fin.elim0 i
  | succ n ih =>
    rw [List.finRange_succ]
    refine Fin.cases ?_ (fun j => ?_) i
    · exact List.mem_cons_self _ _
    · exact List.mem_cons_of_mem _ (List.mem_map.mpr ⟨j, ih j, rfl⟩)

theorem check_certificate_conditions {graph : Graph vertexCount edgeCount}
    {source sink : Fin vertexCount} {value : Nat} {flow : Flow edgeCount}
    {inside : Fin vertexCount → Bool} {potential : Fin vertexCount → Int}
    (h : checkCertificate graph source sink value flow inside potential = true) :
    Feasible graph source sink value flow ∧ SaturatedResidualCut graph source sink flow inside ∧
      NonnegativeResidualCosts graph flow potential := by
  simp only [checkCertificate, Bool.and_eq_true, List.all_eq_true, mem_finRange, true_implies,
    decide_eq_true_eq] at h
  obtain ⟨⟨⟨distinct, sourceInside, sinkOutside⟩, balances⟩, edges⟩ := h
  refine ⟨⟨distinct, (fun e => ⟨(edges e).1, (edges e).2.1⟩), balances⟩,
    ⟨sourceInside, sinkOutside, (fun e => (edges e).2.2.1), (fun e => (edges e).2.2.2.1)⟩, ?_⟩
  intro e
  obtain ⟨_, _, _, _, forward, reverse⟩ := edges e
  constructor
  · intro hf
    exact forward (by omega)
  · intro hr
    have hn := reverse hr
    omega

def candidateCount (candidate : Fin edgeCount → Bool) (flow : Flow edgeCount) : Int :=
  sumFin (fun e => if candidate e then flow e else 0)

def candidateUtility (candidate : Fin edgeCount → Bool) (score : Fin edgeCount → Int)
    (flow : Flow edgeCount) : Int :=
  sumFin (fun e => if candidate e then score e * flow e else 0)

/-- The staff-to-job arcs are exactly the arcs crossing the source+staff / jobs+sink split.
    Flow on those arcs, i.e. the number of assignments, is the certified terminal value. -/
theorem candidate_count_eq_value {graph : Graph vertexCount edgeCount}
    {source sink : Fin vertexCount} {value : Nat} {flow : Flow edgeCount}
    (hf : Feasible graph source sink value flow) {staffSide : Fin vertexCount → Bool}
    (hs : staffSide source = true) (ht : staffSide sink = false)
    (candidate : Fin edgeCount → Bool)
    (crosses : ∀ e, candidate e = (staffSide (graph.tail e) && !staffSide (graph.head e)))
    (noInward : ∀ e, staffSide (graph.head e) = true → staffSide (graph.tail e) = true) :
    candidateCount candidate flow = (value : Int) := by
  rw [← feasible_cut_net_eq_value hf hs ht]
  unfold candidateCount cutNetFlow
  congr 1
  funext e
  rw [crosses e]
  cases h : staffSide (graph.head e) with
  | false => cases t : staffSide (graph.tail e) <;> simp [cutWeight, h, t]
  | true => simp [cutWeight, h, noInward e h]

theorem total_cost_eq_shifted_utility {graph : Graph vertexCount edgeCount}
    (candidate : Fin edgeCount → Bool) (score : Fin edgeCount → Int) (shift : Int)
    (costs : ∀ e, graph.cost e = (if candidate e then shift - score e else 0))
    (flow : Flow edgeCount) :
    totalCost graph flow = shift * candidateCount candidate flow -
      candidateUtility candidate score flow := by
  unfold totalCost candidateCount candidateUtility
  rw [← sumFin_mul_left, ← sumFin_sub]
  congr 1
  funext e
  rw [costs e]
  cases h : candidate e <;> simp [h, Int.sub_mul]

/-- Executable acceptance implies the allocation objective, not only the residual graph
    objective: first maximize selected staff-to-job arcs, then maximize their original
    utility. This holds for all graph sizes and signed integer scores. -/
theorem checked_allocation_maximizes_cardinality_then_utility {graph : Graph vertexCount edgeCount}
    {source sink : Fin vertexCount} {value otherValue : Nat} {flow other : Flow edgeCount}
    {cut staffSide : Fin vertexCount → Bool} {potential : Fin vertexCount → Int}
    (checked : checkCertificate graph source sink value flow cut potential = true)
    (otherFeasible : Feasible graph source sink otherValue other)
    (hs : staffSide source = true) (ht : staffSide sink = false)
    (candidate : Fin edgeCount → Bool) (score : Fin edgeCount → Int) (shift : Int)
    (crosses : ∀ e, candidate e = (staffSide (graph.tail e) && !staffSide (graph.head e)))
    (noInward : ∀ e, staffSide (graph.head e) = true → staffSide (graph.tail e) = true)
    (costs : ∀ e, graph.cost e = (if candidate e then shift - score e else 0)) :
    candidateCount candidate other ≤ candidateCount candidate flow ∧
      (candidateCount candidate other = candidateCount candidate flow →
        candidateUtility candidate score other ≤ candidateUtility candidate score flow) := by
  obtain ⟨hf, hc, hp⟩ := check_certificate_conditions checked
  obtain ⟨hvalue, hcost⟩ := certificates_imply_lexicographic_optimality hf otherFeasible hc hp
  have count := candidate_count_eq_value hf hs ht candidate crosses noInward
  have otherCount := candidate_count_eq_value otherFeasible hs ht candidate crosses noInward
  refine ⟨by simpa only [count, otherCount] using Int.ofNat_le.mpr hvalue, ?_⟩
  intro sameCount
  have sameValue : otherValue = value := by omega
  have lessCost := hcost sameValue
  rw [total_cost_eq_shifted_utility candidate score shift costs flow,
      total_cost_eq_shifted_utility candidate score shift costs other, sameCount] at lessCost
  omega

private theorem sumFin_eq_terms_of_le {n : Nat} (a b : Fin n → Int)
    (leTerms : ∀ i, a i ≤ b i) (sameSum : sumFin a = sumFin b) :
    ∀ i, a i = b i := by
  induction n with
  | zero => intro i; exact Fin.elim0 i
  | succ n ih =>
    have heads := leTerms 0
    have tails := sumFin_le_sumFin (fun i => a i.succ) (fun i => b i.succ)
      (fun i => leTerms i.succ)
    simp only [sumFin_succ] at sameSum
    exact Fin.cases (by omega) (ih _ _ (fun i => leTerms i.succ) (by omega))

/-- On independent components the objectives add. Equality of total cardinality forces
    equality in every component, permitting the second-level utility comparison. -/
theorem component_optima_compose {n : Nat}
    (bestCount bestUtility otherCount otherUtility : Fin n → Int)
    (h : ∀ i, otherCount i ≤ bestCount i ∧
      (otherCount i = bestCount i → otherUtility i ≤ bestUtility i)) :
    sumFin otherCount ≤ sumFin bestCount ∧
      (sumFin otherCount = sumFin bestCount → sumFin otherUtility ≤ sumFin bestUtility) := by
  have hc : ∀ i, otherCount i ≤ bestCount i := fun i => (h i).1
  refine ⟨sumFin_le_sumFin _ _ hc, fun eq => sumFin_le_sumFin _ _ ?_⟩
  intro i
  exact (h i).2 (sumFin_eq_terms_of_le _ _ hc eq i)

/-- The producer can stop shortest-path search at the settled sink. Distances below
    the sink's distance are settled and their arcs relaxed. All other vertices use
    the same terminal delta, even if unreachable. -/
theorem truncated_distances_preserve_nonnegative_reduced_cost
    (reduced tailDelta headDelta sinkDistance : Int)
    (nonnegative : 0 ≤ reduced) (tailBound : tailDelta ≤ sinkDistance)
    (headBound : headDelta ≤ sinkDistance)
    (relaxed : tailDelta < sinkDistance → headDelta ≤ tailDelta + reduced) :
    0 ≤ reduced + tailDelta - headDelta := by
  by_cases settled : tailDelta < sinkDistance
  · have bound := relaxed settled
    omega
  · omega

end StaffMatchingSpec.AllocationCertificate
