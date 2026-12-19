import Std

namespace StaffMatchingSpec.MatchingFeatureScore

-- A signed fixed-point grid, 10⁻¹⁵ per unit. Integer division rounds down;
-- native floating-point comparisons use a tolerance rather than bit equality.
private def unit : Int := 1000000000000000

private def clamp (lo hi x : Int) : Int := max lo (min x hi)
private def clampUnit (x : Int) : Int := clamp 0 unit x

private theorem clamp_bounds (lo hi x : Int) (h : lo ≤ hi) :
    lo ≤ clamp lo hi x ∧ clamp lo hi x ≤ hi :=
  ⟨Int.le_max_left .., Int.max_le.mpr ⟨h, Int.min_le_right ..⟩⟩

private theorem clamp_mono (lo hi : Int) {a b : Int} (h : a ≤ b) :
    clamp lo hi a ≤ clamp lo hi b := by
  apply Int.max_le.mpr
  exact ⟨Int.le_max_left ..,
    Int.le_trans (Int.le_min.mpr ⟨Int.le_trans (Int.min_le_left ..) h, Int.min_le_right ..⟩)
      (Int.le_max_right ..)⟩

private theorem clamp_of_bounds {lo hi x : Int} (h1 : lo ≤ x) (h2 : x ≤ hi) :
    clamp lo hi x = x := by simp [clamp, Int.min_eq_left h2, Int.max_eq_right h1]

private def normSq (xs : List Int) : Nat :=
  (xs.map fun x => x.natAbs * x.natAbs).sum

private def sqrtNewton (n : Nat) : Nat → Nat → Nat
  | 0, x => x
  | fuel + 1, x =>
    let y := (x + n / x) / 2
    if y < x then sqrtNewton n fuel y else x

private def sqrtNat (n : Nat) : Nat :=
  sqrtNewton n (n.log2 + 2) (2 ^ (n.log2 / 2 + 1))

private def vectorCosine (a b : List Int) : Int :=
  let dot := (List.zipWith (· * ·) a b).sum
  let product := normSq a * normSq b
  if product = 0 then unit / 2
  else clampUnit (dot * unit * unit / Int.ofNat (sqrtNat (product * unit.natAbs ^ 2)))

private theorem vector_cosine_bounds (a b : List Int) :
    0 ≤ vectorCosine a b ∧ vectorCosine a b ≤ unit := by
  by_cases h : normSq a * normSq b = 0
  · simp only [vectorCosine, h, if_pos]
    decide
  · simp only [vectorCosine, h, if_false]
    exact clamp_bounds _ _ _ (by decide)

structure Axes where
  skill : Int
  graph : Int
  commute : Int
  tariff : Int
  retention : Int
  deriving Inhabited

structure DemoInput where
  staffEmbedding : List Int
  jobEmbedding : List Int
  staffIsco : List String
  jobIsco : String
  held : List String
  required : List String
  priorClients : List String
  client : String
  distance : Option Int
  pay : Int
  desired : Int
  charge : Int
  retention : Int
  deriving Inhabited

private def hasSubstring (needle : List Char) : List Char → Bool
  | [] => needle.isEmpty
  | ch :: rest => needle.isPrefixOf (ch :: rest) || hasSubstring needle rest

private def credentialRatio (required held : List String) : Int :=
  if required.isEmpty then unit * 85 / 100
  else Int.ofNat (required.countP fun req => held.any fun q => hasSubstring req.toList q.toList) *
    unit / Int.ofNat required.length

def demoFeatureAxes (x : DemoInput) : Axes :=
  let cosine := vectorCosine x.staffEmbedding x.jobEmbedding
  let skill := clampUnit ((88 * cosine) / 100 + if x.staffIsco.contains x.jobIsco then 12 * unit / 100 else 0)
  let graph := clamp (15 * unit / 100) unit
    ((85 * credentialRatio x.required x.held) / 100 +
      if x.priorClients.contains x.client then 15 * unit / 100 else 0)
  let commute := clamp (15 * unit / 100) (99 * unit / 100)
    (unit - x.distance.getD (14 * unit) / 45)
  let pay := clamp (20 * unit / 100) (98 * unit / 100)
    (78 * unit / 100 + (x.pay - x.desired) * unit / 1500)
  let margin := clamp (15 * unit / 100) (40 * unit / 100)
    (if 0 < x.charge then (x.charge - x.pay) * unit / x.charge else unit / 4)
  let tariff := clamp (15 * unit / 100) (99 * unit / 100) ((70 * pay + 75 * margin) / 100)
  let retention := clamp (10 * unit / 100) (99 * unit / 100)
    ((65 * x.retention + 20 * commute + 15 * skill) / 100)
  ⟨skill, graph, commute, tariff, retention⟩

theorem demo_features_respect_axis_bounds (x : DemoInput) :
    let a := demoFeatureAxes x
    (0 ≤ a.skill ∧ a.skill ≤ unit) ∧ (15 * unit / 100 ≤ a.graph ∧ a.graph ≤ unit) ∧
    (15 * unit / 100 ≤ a.commute ∧ a.commute ≤ 99 * unit / 100) ∧
    (15 * unit / 100 ≤ a.tariff ∧ a.tariff ≤ 99 * unit / 100) ∧
    (10 * unit / 100 ≤ a.retention ∧ a.retention ≤ 99 * unit / 100) := by
  exact ⟨clamp_bounds _ _ _ (by decide), clamp_bounds _ _ _ (by decide),
    clamp_bounds _ _ _ (by decide), clamp_bounds _ _ _ (by decide), clamp_bounds _ _ _ (by decide)⟩

theorem demo_longer_commute_cannot_improve_commute_axis (x : DemoInput) (a b : Int) (h : a ≤ b) :
    (demoFeatureAxes { x with distance := some b }).commute ≤
      (demoFeatureAxes { x with distance := some a }).commute := by
  apply clamp_mono
  exact Int.sub_le_sub_left (Int.ediv_le_ediv (by decide) h) _

private def sumAxes (a : Axes) : Int := a.skill + a.graph + a.commute + a.tariff + a.retention

private def dotAxes (w a : Axes) : Int :=
  w.skill * a.skill + w.graph * a.graph + w.commute * a.commute +
    w.tariff * a.tariff + w.retention * a.retention

def demoWeightedScore (w a : Axes) : Int :=
  clampUnit (if 0 < sumAxes w then dotAxes w a / sumAxes w else sumAxes a / 5)

theorem demo_zero_weights_use_equal_share (a : Axes) :
    demoWeightedScore ⟨0, 0, 0, 0, 0⟩ a = clampUnit (sumAxes a / 5) := rfl

theorem demo_weighted_score_is_between_axis_bounds (w a : Axes) (lo hi : Int)
    (w1 : 0 ≤ w.skill) (w2 : 0 ≤ w.graph) (w3 : 0 ≤ w.commute)
    (w4 : 0 ≤ w.tariff) (w5 : 0 ≤ w.retention)
    (l1 : lo ≤ a.skill) (l2 : lo ≤ a.graph) (l3 : lo ≤ a.commute)
    (l4 : lo ≤ a.tariff) (l5 : lo ≤ a.retention)
    (h1 : a.skill ≤ hi) (h2 : a.graph ≤ hi) (h3 : a.commute ≤ hi)
    (h4 : a.tariff ≤ hi) (h5 : a.retention ≤ hi)
    (lo0 : 0 ≤ lo) (hi1 : hi ≤ unit) :
    lo ≤ demoWeightedScore w a ∧ demoWeightedScore w a ≤ hi := by
  have ⟨left, right⟩ :
      let n := if 0 < sumAxes w then dotAxes w a / sumAxes w else sumAxes a / 5
      lo ≤ n ∧ n ≤ hi := by
    dsimp only
    split
    next positive =>
      constructor
      · apply (Int.le_ediv_iff_mul_le positive).mpr
        unfold dotAxes sumAxes
        rw [Int.mul_add, Int.mul_add, Int.mul_add, Int.mul_add]
        simp only [Int.mul_comm lo]
        exact Int.add_le_add (Int.add_le_add (Int.add_le_add (Int.add_le_add
          (Int.mul_le_mul_of_nonneg_left l1 w1) (Int.mul_le_mul_of_nonneg_left l2 w2))
          (Int.mul_le_mul_of_nonneg_left l3 w3)) (Int.mul_le_mul_of_nonneg_left l4 w4))
          (Int.mul_le_mul_of_nonneg_left l5 w5)
      · apply Int.ediv_le_of_le_mul positive
        unfold dotAxes sumAxes
        rw [Int.mul_add, Int.mul_add, Int.mul_add, Int.mul_add]
        simp only [Int.mul_comm hi]
        exact Int.add_le_add (Int.add_le_add (Int.add_le_add (Int.add_le_add
          (Int.mul_le_mul_of_nonneg_left h1 w1) (Int.mul_le_mul_of_nonneg_left h2 w2))
          (Int.mul_le_mul_of_nonneg_left h3 w3)) (Int.mul_le_mul_of_nonneg_left h4 w4))
          (Int.mul_le_mul_of_nonneg_left h5 w5)
    next =>
      unfold sumAxes
      omega
  unfold demoWeightedScore clampUnit
  rw [clamp_of_bounds (Int.le_trans lo0 left) (Int.le_trans right hi1)]
  exact ⟨left, right⟩

theorem demo_weighted_score_is_monotone (w a b : Axes)
    (w1 : 0 ≤ w.skill) (w2 : 0 ≤ w.graph) (w3 : 0 ≤ w.commute)
    (w4 : 0 ≤ w.tariff) (w5 : 0 ≤ w.retention)
    (h1 : a.skill ≤ b.skill) (h2 : a.graph ≤ b.graph) (h3 : a.commute ≤ b.commute)
    (h4 : a.tariff ≤ b.tariff) (h5 : a.retention ≤ b.retention) :
    demoWeightedScore w a ≤ demoWeightedScore w b := by
  unfold demoWeightedScore clampUnit
  apply clamp_mono
  split
  next positive =>
    apply Int.ediv_le_ediv positive
    unfold dotAxes
    exact Int.add_le_add (Int.add_le_add (Int.add_le_add (Int.add_le_add
      (Int.mul_le_mul_of_nonneg_left h1 w1) (Int.mul_le_mul_of_nonneg_left h2 w2))
      (Int.mul_le_mul_of_nonneg_left h3 w3)) (Int.mul_le_mul_of_nonneg_left h4 w4))
      (Int.mul_le_mul_of_nonneg_left h5 w5)
  next =>
    unfold sumAxes
    omega

private def feedbackDelta (verdict : String) : Int :=
  match verdict with
  | "ACCEPT" => 6 * unit / 100
  | "MODIFY" => -5 * unit / 100
  | "REJECT" => -22 * unit / 100
  | _ => 0

def demoPersonalizedScore (score : Int) (verdict : String) : Int :=
  clampUnit (score + feedbackDelta verdict)

def demoFinalScore (score pluginDeltaBp : Int) : Int :=
  clampUnit (score + clamp (-1500) 1500 pluginDeltaBp * (unit / 10000))

def demoRoundedScore (places : Nat) (score : Int) : Int :=
  (score * 10 ^ places + unit / 2) / unit

theorem demo_score_adjustments_are_bounded (score pluginDeltaBp : Int) (verdict : String) :
    (0 ≤ demoPersonalizedScore score verdict ∧ demoPersonalizedScore score verdict ≤ unit) ∧
    (0 ≤ demoFinalScore score pluginDeltaBp ∧ demoFinalScore score pluginDeltaBp ≤ unit) :=
  ⟨clamp_bounds _ _ _ (by decide), clamp_bounds _ _ _ (by decide)⟩

theorem demo_feedback_accept_does_not_penalize_and_rejection_does_not_reward (score : Int)
    (lo : 0 ≤ score) (hi : score ≤ unit) :
    demoPersonalizedScore score "REJECT" ≤ demoPersonalizedScore score "MODIFY" ∧
    demoPersonalizedScore score "MODIFY" ≤ score ∧ score ≤ demoPersonalizedScore score "ACCEPT" := by
  have hs := clamp_of_bounds lo hi
  simp only [demoPersonalizedScore, clampUnit, feedbackDelta]
  refine ⟨clamp_mono _ _ (by unfold unit; omega), ?_, ?_⟩
  · calc
      _ ≤ clamp 0 unit score := clamp_mono _ _ (by unfold unit; omega)
      _ = score := hs
  · calc
      score = clamp 0 unit score := hs.symm
      _ ≤ _ := clamp_mono _ _ (by unfold unit; omega)

theorem demo_rounded_score_preserves_weak_order (places : Nat) (a b : Int) (h : a ≤ b) :
    demoRoundedScore places a ≤ demoRoundedScore places b := by
  apply Int.ediv_le_ediv (by decide)
  apply Int.add_le_add_right
  apply Int.mul_le_mul_of_nonneg_right h
  induction places with
  | zero => decide
  | succ n ih => rw [Int.pow_succ]; exact Int.mul_nonneg ih (by decide)

def demoAllocationUtilityBp (score pluginDeltaBp : Int) (pinned : Bool) : Int :=
  demoRoundedScore 4 (demoFinalScore score pluginDeltaBp) + if pinned then 5000 else 0

theorem demo_pin_boost_preserves_utility_difference (score pluginDeltaBp : Int) :
    demoAllocationUtilityBp score pluginDeltaBp true =
      demoAllocationUtilityBp score pluginDeltaBp false + 5000 := by
  simp [demoAllocationUtilityBp]

-- Components are in units of 10⁻¹⁰⁰ so the SQL admissibility boundary is exact.
-- None represents a null or nonfinite component; shape records 1D, lower-bound-1 arrays only.
structure ProductionEmbedding where
  shape : Bool
  components : List (Option Int)
  deriving Inhabited

private def validProductionEmbedding (e : ProductionEmbedding) : Bool :=
  e.shape && decide (e.components.length ≤ 4096) &&
    e.components.all (fun x => x.any fun v => decide (v.natAbs ≤ 10 ^ 100)) &&
    e.components.any (fun x => x.any (· != 0))

def productionCosine (a b : ProductionEmbedding) : Int :=
  if a.components.length = b.components.length && validProductionEmbedding a && validProductionEmbedding b then
    vectorCosine (a.components.map (·.getD 0)) (b.components.map (·.getD 0))
  else unit / 2

theorem production_cosine_falls_back_on_invalid_vectors (a b : ProductionEmbedding)
    (h : a.components.length ≠ b.components.length ∨ validProductionEmbedding a = false ∨
      validProductionEmbedding b = false) :
    productionCosine a b = unit / 2 := by
  rcases h with h | h | h <;> simp [productionCosine, h]

theorem production_cosine_is_normalized (a b : ProductionEmbedding) :
    0 ≤ productionCosine a b ∧ productionCosine a b ≤ unit := by
  unfold productionCosine
  split
  · exact vector_cosine_bounds ..
  · decide

def productionGraph (required held : List String) : Int :=
  if required.isEmpty then 88 * unit / 100
  else clamp (15 * unit / 100) unit
    (Int.ofNat (required.countP fun req => held.contains req) * unit / Int.ofNat required.length)

theorem production_graph_bounds_and_default (required held : List String) :
    (15 * unit / 100 ≤ productionGraph required held ∧ productionGraph required held ≤ unit) ∧
    (required = [] → productionGraph required held = 88 * unit / 100) := by
  constructor
  · unfold productionGraph
    split
    · decide
    · exact clamp_bounds _ _ _ (by decide)
  · rintro rfl
    rfl

-- SQL RANK assigns the same rank to ties and counts every preceding row.
def productionRank (score : Int) (scores : List Int) : Nat :=
  1 + scores.countP fun other => decide (score < other)

theorem production_rank_is_bounded (score : Int) (scores : List Int) :
    1 ≤ productionRank score scores ∧ productionRank score scores ≤ scores.length + 1 := by
  have h := List.countP_le_length (fun other => decide (score < other)) (l := scores)
  unfold productionRank
  omega

theorem production_rank_improves_when_score_increases (a b : Int) (scores : List Int) (h : a ≤ b) :
    productionRank b scores ≤ productionRank a scores := by
  unfold productionRank
  apply Nat.add_le_add_left
  induction scores with
  | nil => exact Nat.le_refl _
  | cons head tail ih =>
    simp only [List.countP_cons]
    by_cases hb : b < head
    · have ha := Int.lt_of_le_of_lt h hb
      simp [ha, hb, ih]
    · by_cases ha : a < head <;> simp [ha, hb] <;> omega

def productionRrf (vectorRank lexicalRank : Nat) : Int :=
  unit / (60 + (vectorRank : Int)) + unit / (60 + (lexicalRank : Int))

theorem production_rrf_has_rank_one_upper_bound (a b : Nat) (ha : 1 ≤ a) (hb : 1 ≤ b) :
    0 ≤ productionRrf a b ∧ productionRrf a b ≤ 2 * (unit / 61) := by
  have bound (n : Nat) (hn : 1 ≤ n) : unit / (60 + (n : Int)) ≤ unit / 61 := by
    have p : 0 < 60 + (n : Int) := by omega
    have h : unit / (60 + (n : Int)) < unit / 61 + 1 := by
      apply Int.ediv_lt_of_lt_mul p
      change 1000000000000000 < 16393442622951 * (60 + (n : Int))
      omega
    omega
  unfold productionRrf
  have a0 := Int.ediv_nonneg (a := unit) (b := 60 + (a : Int)) (by decide) (by omega)
  have b0 := Int.ediv_nonneg (a := unit) (b := 60 + (b : Int)) (by decide) (by omega)
  have a1 := bound a ha
  have b1 := bound b hb
  omega

-- The inputs are nonnegative by the production schema constraints. Compare the
-- complete sum before returning it in the SMALLINT result column.
def productionCommuteMinutes (travel walk : Nat) (cap : Int) : Option Nat :=
  if ((travel + walk : Nat) : Int) ≤ cap then some (travel + walk) else none

theorem production_commute_rejects_over_cap (travel walk : Nat) (cap : Int) :
    productionCommuteMinutes travel walk cap = none ↔ cap < ((travel + walk : Nat) : Int) := by
  unfold productionCommuteMinutes
  split <;> simp <;> omega

theorem production_accepted_commute_fits_smallint (travel walk minutes : Nat) (cap : Int)
    (hc : cap ≤ 32767) (hm : productionCommuteMinutes travel walk cap = some minutes) :
    minutes = travel + walk ∧ (minutes : Int) ≤ cap ∧ minutes ≤ 32767 := by
  unfold productionCommuteMinutes at hm
  split at hm
  next h =>
    have eq := Option.some.inj hm
    subst minutes
    exact ⟨rfl, h, by omega⟩
  next => contradiction

def productionRouteAxis (limit observed : Nat) : Int :=
  max 0 (((limit : Int) - (observed : Int)) * unit / (limit : Int))

theorem production_route_axis_is_normalized (limit observed : Nat) (hlimit : 0 < limit) :
    0 ≤ productionRouteAxis limit observed ∧ productionRouteAxis limit observed ≤ unit ∧
    (limit ≤ observed → productionRouteAxis limit observed = 0) := by
  have limitPositive : 0 < (limit : Int) := by omega
  have unitNonneg : 0 ≤ unit := by decide
  unfold productionRouteAxis
  refine ⟨Int.le_max_left .., Int.max_le.mpr ⟨unitNonneg, ?_⟩, ?_⟩
  · apply Int.ediv_le_of_le_mul limitPositive
    rw [Int.mul_comm unit]
    exact Int.mul_le_mul_of_nonneg_right (by omega) unitNonneg
  · intro hlo
    apply Int.max_eq_left
    apply Int.ediv_le_of_le_mul limitPositive
    rw [Int.zero_mul]
    exact Int.mul_nonpos_of_nonpos_of_nonneg (by omega) unitNonneg

def productionTopKScore (rrf graph : Int) : Int := (70 * rrf + 30 * graph) / 100

def productionUtilityBp (rrf graph : Int) : Int :=
  ((210 * rrf + 3 * graph) * 1000 + unit / 2) / unit

theorem production_top_k_and_utility_are_monotone (rrf graph rrf' graph' : Int)
    (hr : rrf ≤ rrf') (hg : graph ≤ graph') :
    productionTopKScore rrf graph ≤ productionTopKScore rrf' graph' ∧
    productionUtilityBp rrf graph ≤ productionUtilityBp rrf' graph' := by
  constructor <;> simp only [productionTopKScore, productionUtilityBp] <;>
    apply Int.ediv_le_ediv (by decide) <;> omega

end StaffMatchingSpec.MatchingFeatureScore
