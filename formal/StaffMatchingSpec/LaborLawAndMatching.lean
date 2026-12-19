namespace StaffMatchingSpec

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

def normalizedBatchScoreParts (weights features : Array Nat) : Int × Int :=
  (weights.zip features).foldl (fun (num, den) (w, f) => (num + (w : Int) * f, den + w)) (0, 0)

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

end StaffMatchingSpec
