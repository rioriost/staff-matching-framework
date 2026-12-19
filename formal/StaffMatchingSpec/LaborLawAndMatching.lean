namespace StaffMatchingSpec

structure CandidatePlacementInput where
  permitted : Bool
  specialClause : Bool
  monthlyCap : Nat
  annualCap : Nat
  specialMonthsCap : Nat
  holidayDaysCap : Nat
  monthly : Nat
  annual : Nat
  specialMonths : Nat
  holidayDays : Nat
  clientDays : Nat
  formerEmployee : Bool

def isThreeSixCompliant (inp : CandidatePlacementInput) : Bool :=
  decide (inp.monthly ≤ (if inp.specialClause then inp.monthlyCap else min inp.monthlyCap 2700) ∧
    inp.annual ≤ (if inp.specialClause then inp.annualCap else min inp.annualCap 21600) ∧
    inp.specialMonths ≤ inp.specialMonthsCap ∧ inp.holidayDays ≤ inp.holidayDaysCap ∧ inp.monthly < 6000)

theorem three_six_compliance_keeps_all_limits (inp : CandidatePlacementInput) :
    isThreeSixCompliant inp = true ↔
      inp.monthly ≤ inp.monthlyCap ∧ inp.annual ≤ inp.annualCap ∧
      inp.specialMonths ≤ inp.specialMonthsCap ∧ inp.holidayDays ≤ inp.holidayDaysCap ∧
      inp.monthly < 6000 ∧
      (inp.specialClause = false → inp.monthly ≤ 2700 ∧ inp.annual ≤ 21600) := by
  cases inp with
  | mk permitted specialClause monthlyCap annualCap specialMonthsCap holidayDaysCap
      monthly annual specialMonths holidayDays clientDays formerEmployee =>
    cases specialClause <;> simp [isThreeSixCompliant, Nat.le_min, and_assoc, and_left_comm, and_comm]

def isLaborLawCompliant (inp : CandidatePlacementInput) : Bool :=
  inp.permitted && isThreeSixCompliant inp && decide (inp.clientDays < 1095) && !inp.formerEmployee

theorem demo_placement_requires_every_labor_gate (inp : CandidatePlacementInput) :
    isLaborLawCompliant inp = true ↔
      inp.permitted = true ∧ isThreeSixCompliant inp = true ∧
      inp.clientDays < 1095 ∧ inp.formerEmployee = false := by
  simp [isLaborLawCompliant, Bool.and_eq_true, and_assoc]

/-- Japanese Worker Dispatching Act Art. 40-2 / 40-3 & Labor Standards Candidate/Job Edge Input -/
structure DispatchComplianceInput where
  dispatchEndDay : Nat
  orgUnitConflictDay : Nat
  individualConflictDay : Nat
  isIndefiniteEmployment : Bool
  offeredWageYen : Nat
  regionalMinWageYen : Nat
  restHoursBeforeShift : Nat
  deriving DecidableEq, Repr

/-- Hard Legal Feasibility Predicate (INV-LABOR-03). Conflict dates are the first barred days. -/
def isLegallyFeasibleEdge (inp : DispatchComplianceInput) : Bool :=
  let orgOk := decide (inp.dispatchEndDay < inp.orgUnitConflictDay)
  let indOk := inp.isIndefiniteEmployment || decide (inp.dispatchEndDay < inp.individualConflictDay)
  let wageOk := decide (inp.offeredWageYen ≥ inp.regionalMinWageYen)
  let restOk := decide (inp.restHoursBeforeShift ≥ 11)
  orgOk && indOk && wageOk && restOk

/-- Theorem 3 (INV-LABOR-03): Ending on or after the workplace conflict date invalidates the edge. -/
theorem labour_law_conflict_hard_constraint
    (inp : DispatchComplianceInput)
    (h_at_or_after : inp.orgUnitConflictDay ≤ inp.dispatchEndDay) :
    isLegallyFeasibleEdge inp = false := by
  unfold isLegallyFeasibleEdge
  simp [Nat.not_lt_of_ge h_at_or_after]

/-- Theorem 3b: Ending on or after the individual conflict date invalidates fixed-term edges. -/
theorem individual_conflict_date_hard_constraint
    (inp : DispatchComplianceInput)
    (h_fixed : inp.isIndefiniteEmployment = false)
    (h_at_or_after : inp.individualConflictDay ≤ inp.dispatchEndDay) :
    isLegallyFeasibleEdge inp = false := by
  unfold isLegallyFeasibleEdge
  simp [h_fixed, Nat.not_lt_of_ge h_at_or_after]

/-- Theorem 3c: Offered wage below regional minimum wage invalidates edge -/
theorem minimum_wage_hard_constraint
    (inp : DispatchComplianceInput)
    (h_low : inp.offeredWageYen < inp.regionalMinWageYen) :
    isLegallyFeasibleEdge inp = false := by
  unfold isLegallyFeasibleEdge
  have h_not_ge : ¬ (inp.offeredWageYen ≥ inp.regionalMinWageYen) := Nat.not_le_of_gt h_low
  simp [h_not_ge]

theorem dispatch_feasible_iff (inp : DispatchComplianceInput) :
    isLegallyFeasibleEdge inp = true ↔
      inp.dispatchEndDay < inp.orgUnitConflictDay ∧
      (inp.isIndefiniteEmployment = true ∨ inp.dispatchEndDay < inp.individualConflictDay) ∧
      inp.regionalMinWageYen ≤ inp.offeredWageYen ∧ 11 ≤ inp.restHoursBeforeShift := by
  simp [isLegallyFeasibleEdge, Bool.and_eq_true, Bool.or_eq_true, and_assoc]

/-- Offsets are finite calendar days; `none` represents a non-finite endpoint. -/
structure DispatchTermInput where
  startDay : Option Int
  endDay : Option Int
  recordedDays : Int
  occupationExempt : Bool
  workerEligible : Bool
  workerVerified : Bool

/-- The configured duration and exemption check, separate from the other hard constraints. -/
def isDispatchTermEligible (inp : DispatchTermInput) : Bool :=
  match inp.startDay, inp.endDay with
  | some start, some finish =>
    decide (start ≤ finish ∧ 0 < inp.recordedDays) &&
      (decide (31 ≤ inp.recordedDays ∧ 30 ≤ finish - start) ||
        inp.occupationExempt || (inp.workerEligible && inp.workerVerified))
  | _, _ => false

theorem short_dispatch_requires_verified_exception (inp : DispatchTermInput)
    (short : inp.recordedDays < 31) (notExempt : inp.occupationExempt = false)
    (unverified : inp.workerVerified = false) : isDispatchTermEligible inp = false := by
  have notOrdinary := Int.not_le.mpr short
  unfold isDispatchTermEligible
  cases inp.startDay <;> cases inp.endDay <;> simp [notOrdinary, notExempt, unverified]

/-- Unnormalized single-feature update model in fixed-point basis points (INV-LEARN-04). -/
def scoreWithWeight (w : Int) (feature : Int) : Int :=
  w * feature

def updateWeightPositive (w : Int) (eta : Int) (feature : Int) : Int :=
  w + eta * feature

def updateWeightNegative (w : Int) (eta : Int) (feature : Int) : Int :=
  w - eta * feature

/-- Theorem 4 (INV-LEARN-04): Positive operator evaluation strictly increases candidate score for positive feature & learning rate -/
theorem feedback_monotone_shift_positive
    (w eta feature : Int)
    (h_eta : 0 < eta)
    (h_feat : 0 < feature) :
    scoreWithWeight w feature < scoreWithWeight (updateWeightPositive w eta feature) feature := by
  unfold scoreWithWeight updateWeightPositive
  rw [Int.add_mul]
  have h_prod_pos : 0 < (eta * feature) * feature :=
    Int.mul_pos (Int.mul_pos h_eta h_feat) h_feat
  omega

/-- Theorem 4b: Negative operator evaluation strictly decreases candidate score for positive feature & learning rate -/
theorem feedback_monotone_shift_negative
    (w eta feature : Int)
    (h_eta : 0 < eta)
    (h_feat : 0 < feature) :
    scoreWithWeight (updateWeightNegative w eta feature) feature < scoreWithWeight w feature := by
  unfold scoreWithWeight updateWeightNegative
  rw [Int.sub_mul]
  have h_prod_pos : 0 < (eta * feature) * feature :=
    Int.mul_pos (Int.mul_pos h_eta h_feat) h_feat
  omega

inductive FeedbackVerdict where
  | accept
  | modify
  | reject

def updateWeightBp (current : Nat) (verdict : FeedbackVerdict) (step : Nat) : Nat :=
  match verdict with
  | .accept => min 3000 (current + step)
  | .modify => max 500 (current - step / 2)
  | .reject => max 500 (current - step)

theorem feedback_weight_preserves_bounds (current step : Nat) (verdict : FeedbackVerdict)
    (lower : 500 ≤ current) (upper : current ≤ 3000) :
    500 ≤ updateWeightBp current verdict step ∧ updateWeightBp current verdict step ≤ 3000 := by
  cases verdict <;> simp only [updateWeightBp] <;> omega

theorem feedback_weight_follows_verdict (current step : Nat) (verdict : FeedbackVerdict)
    (lower : 500 ≤ current) (upper : current ≤ 3000) :
    match verdict with
    | .accept => current ≤ updateWeightBp current verdict step
    | _ => updateWeightBp current verdict step ≤ current := by
  cases verdict <;> simp only [updateWeightBp] <;> omega

inductive FeedbackAxisSignal where
  | none
  | positive
  | concern
  deriving Inhabited

/-- Resolved signals only; deciding the primary axis and parsing notes are separate. -/
def proposeFeedbackBatch (axis : Nat) (verdict : FeedbackVerdict) (step : Nat)
    (weights : Array Nat) (signals : Array FeedbackAxisSignal) : Array Nat :=
  weights.mapIdx fun i weight =>
    if i == axis then updateWeightBp weight verdict step
    else
      let secondaryStep := max 40 (step / 2)
      match signals[i]! with
      | .none => weight
      | .positive => updateWeightBp weight .accept secondaryStep
      | .concern =>
        let secondaryVerdict := match verdict with | .reject => .reject | _ => .modify
        updateWeightBp weight secondaryVerdict secondaryStep

theorem feedback_batch_preserves_shape_and_bounds (axis step : Nat) (verdict : FeedbackVerdict)
    (weights : Array Nat) (signals : Array FeedbackAxisSignal)
    (bounded : ∀ i (h : i < weights.size), 500 ≤ weights[i] ∧ weights[i] ≤ 3000) :
    (proposeFeedbackBatch axis verdict step weights signals).size = weights.size ∧
      ∀ i (h : i < (proposeFeedbackBatch axis verdict step weights signals).size),
        500 ≤ (proposeFeedbackBatch axis verdict step weights signals)[i] ∧
        (proposeFeedbackBatch axis verdict step weights signals)[i] ≤ 3000 := by
  have sameSize : (proposeFeedbackBatch axis verdict step weights signals).size = weights.size := by
    simp [proposeFeedbackBatch, Array.size_mapIdx]
  refine ⟨sameSize, ?_⟩
  intro i h
  have inBounds := bounded i (sameSize ▸ h)
  simp only [proposeFeedbackBatch, Array.getElem_mapIdx]
  split
  · exact feedback_weight_preserves_bounds _ _ _ inBounds.1 inBounds.2
  · split
    · exact inBounds
    · exact feedback_weight_preserves_bounds _ _ _ inBounds.1 inBounds.2
    · exact feedback_weight_preserves_bounds _ _ _ inBounds.1 inBounds.2

def normalizedBatchScoreParts (weights features : Array Nat) : Int × Int :=
  (weights.zip features).foldl (fun (num, den) (w, f) => (num + (w : Int) * f, den + w)) (0, 0)

private theorem boundedScoreFold (pairs : List (Nat × Nat)) (start : Int × Int)
    (bounds : ∀ pair ∈ pairs, pair.2 ≤ 10000)
    (den : 0 ≤ start.2) (num : 0 ≤ start.1) (upper : start.1 ≤ 10000 * start.2) :
    let score := pairs.foldl (fun (n, d) (w, f) => (n + (w : Int) * f, d + w)) start
    0 ≤ score.2 ∧ 0 ≤ score.1 ∧ score.1 ≤ 10000 * score.2 := by
  induction pairs generalizing start with
  | nil => exact ⟨den, num, upper⟩
  | cons pair rest ih =>
    rcases pair with ⟨w, f⟩
    have feature : (f : Int) ≤ 10000 := by exact_mod_cast bounds (w, f) (by simp)
    have weight : 0 ≤ (w : Int) := Int.ofNat_nonneg w
    have contribution := Int.mul_nonneg weight (Int.ofNat_nonneg f)
    have cap := Int.mul_le_mul_of_nonneg_left feature weight
    simp only [List.foldl_cons]
    apply ih
    · intro pair member
      exact bounds pair (List.mem_cons_of_mem _ member)
    · change 0 ≤ start.2 + w
      omega
    · change 0 ≤ start.1 + (w : Int) * f
      omega
    · change start.1 + (w : Int) * f ≤ 10000 * (start.2 + w)
      rw [Int.mul_add, Int.mul_comm 10000 (w : Int)]
      omega

theorem normalized_batch_score_in_range (weights features : Array Nat)
    (bounds : ∀ pair ∈ (weights.zip features).toList, pair.2 ≤ 10000) :
    let score := normalizedBatchScoreParts weights features
    0 ≤ score.2 ∧ 0 ≤ score.1 ∧ score.1 ≤ 10000 * score.2 := by
  unfold normalizedBatchScoreParts
  rw [← Array.foldl_toList]
  exact boundedScoreFold _ (0, 0) bounds (by decide) (by decide) (by decide)

/-- Exact version of the 1e-12 guard on normalized scores, with numerators in basis points. -/
def normalizedBatchGuard (verdict : FeedbackVerdict) (before after : Int × Int) : Bool :=
  let crossDelta := after.1 * before.2 - before.1 * after.2
  let directed := match verdict with | .accept => crossDelta | _ => -crossDelta
  decide (directed * 100000000 > before.2 * after.2)

theorem normalized_batch_guard_requires_strict_movement (verdict : FeedbackVerdict)
    (before after : Int × Int) (hb : 0 < before.2) (ha : 0 < after.2)
    (guard : normalizedBatchGuard verdict before after = true) :
    match verdict with
    | .accept => before.1 * after.2 < after.1 * before.2
    | _ => after.1 * before.2 < before.1 * after.2 := by
  have positive := Int.mul_pos hb ha
  cases verdict <;> simp only [normalizedBatchGuard, decide_eq_true_eq] at guard <;> omega

/-- Numerator and denominator of the normalized score in feature basis points.
`otherWeight` sums the unchanged weights and `otherWeightedFeatures` sums their weighted features. -/
def normalizedScoreParts (weight feature otherWeight otherWeightedFeatures : Int) : Int × Int :=
  (weight * feature + otherWeightedFeatures, weight + otherWeight)

theorem normalized_single_axis_score_in_range (weight feature otherWeight otherWeightedFeatures : Int)
    (weightNonnegative : 0 ≤ weight) (featureMin : 0 ≤ feature) (featureMax : feature ≤ 10000)
    (otherMin : 0 ≤ otherWeightedFeatures) (otherMax : otherWeightedFeatures ≤ 10000 * otherWeight) :
    let score := normalizedScoreParts weight feature otherWeight otherWeightedFeatures
    0 ≤ score.1 ∧ score.1 ≤ 10000 * score.2 := by
  have nonnegative := Int.mul_nonneg weightNonnegative featureMin
  have bounded := Int.mul_le_mul_of_nonneg_left featureMax weightNonnegative
  change 0 ≤ weight * feature + otherWeightedFeatures ∧
    weight * feature + otherWeightedFeatures ≤ 10000 * (weight + otherWeight)
  rw [Int.mul_add, Int.mul_comm 10000 weight]
  omega

/-- With positive denominators, the sign of this difference of cross-products gives the score direction. -/
def normalizedScoreCrossDelta
    (before after feature otherWeight otherWeightedFeatures : Int) : Int :=
  let (beforeNum, beforeDen) := normalizedScoreParts before feature otherWeight otherWeightedFeatures
  let (afterNum, afterDen) := normalizedScoreParts after feature otherWeight otherWeightedFeatures
  afterNum * beforeDen - beforeNum * afterDen

/-- Direction depends on the actual weight change and the feature relative to the other axes'
weighted mean. Either factor is zero for an unchanged score. -/
theorem normalized_single_axis_direction (before after feature otherWeight otherWeightedFeatures : Int) :
    normalizedScoreCrossDelta before after feature otherWeight otherWeightedFeatures =
      (after - before) * (feature * otherWeight - otherWeightedFeatures) := by
  unfold normalizedScoreCrossDelta normalizedScoreParts
  simp only [Int.add_mul, Int.mul_add, Int.sub_mul, Int.mul_sub]
  simp only [Int.mul_assoc, Int.mul_comm, Int.mul_left_comm]
  omega

/-- Accept raises the weight of a 0.2 feature against four equally weighted 0.8 features,
lowering the normalized score. -/
theorem normalized_single_axis_accept_can_lower_score :
    normalizedScoreCrossDelta 1500 (updateWeightBp 1500 .accept 180) 2000
      (4 * 1500) (4 * 1500 * 8000) < 0 := by
  decide

/-- Wasm Plugin Score Adjustment Clamp in Basis Points [-1500, +1500] ([-0.15, +0.15]) (INV-WASM-05) -/
def clampPluginDeltaBp (deltaBp : Int) : Int :=
  if deltaBp < -1500 then -1500
  else if 1500 < deltaBp then 1500
  else deltaBp

/-- Theorem 5 (INV-WASM-05): Clamped plugin delta is always strictly bounded within [-1500, +1500] basis points -/
theorem wasm_delta_bounded_clamp (deltaBp : Int) :
    -1500 ≤ clampPluginDeltaBp deltaBp ∧ clampPluginDeltaBp deltaBp ≤ 1500 := by
  unfold clampPluginDeltaBp
  split
  · omega
  · split
    · omega
    · omega

theorem wasm_delta_clamp_is_exact (deltaBp : Int) :
    (deltaBp ≤ -1500 → clampPluginDeltaBp deltaBp = -1500) ∧
    (-1500 ≤ deltaBp → deltaBp ≤ 1500 → clampPluginDeltaBp deltaBp = deltaBp) ∧
    (1500 ≤ deltaBp → clampPluginDeltaBp deltaBp = 1500) := by
  unfold clampPluginDeltaBp
  split
  · omega
  · split <;> omega

end StaffMatchingSpec
