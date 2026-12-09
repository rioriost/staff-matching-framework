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

/-- Hard Legal Feasibility Predicate (INV-LABOR-03) -/
def isLegallyFeasibleEdge (inp : DispatchComplianceInput) : Bool :=
  let orgOk := decide (inp.dispatchEndDay ≤ inp.orgUnitConflictDay)
  let indOk := inp.isIndefiniteEmployment || decide (inp.dispatchEndDay ≤ inp.individualConflictDay)
  let wageOk := decide (inp.offeredWageYen ≥ inp.regionalMinWageYen)
  let restOk := decide (inp.restHoursBeforeShift ≥ 11)
  orgOk && indOk && wageOk && restOk

/-- Theorem 3 (INV-LABOR-03): Exceeding organizational conflict date unconditionally invalidates edge -/
theorem labour_law_conflict_hard_constraint
    (inp : DispatchComplianceInput)
    (h_exceed : inp.orgUnitConflictDay < inp.dispatchEndDay) :
    isLegallyFeasibleEdge inp = false := by
  unfold isLegallyFeasibleEdge
  have h_not_le : ¬ (inp.dispatchEndDay ≤ inp.orgUnitConflictDay) := Nat.not_le_of_gt h_exceed
  simp [h_not_le]

/-- Theorem 3b: Exceeding individual 3-year conflict date for fixed-term staff invalidates edge -/
theorem individual_conflict_date_hard_constraint
    (inp : DispatchComplianceInput)
    (h_fixed : inp.isIndefiniteEmployment = false)
    (h_exceed : inp.individualConflictDay < inp.dispatchEndDay) :
    isLegallyFeasibleEdge inp = false := by
  unfold isLegallyFeasibleEdge
  have h_not_le : ¬ (inp.dispatchEndDay ≤ inp.individualConflictDay) := Nat.not_le_of_gt h_exceed
  simp [h_fixed, h_not_le]

/-- Theorem 3c: Offered wage below regional minimum wage invalidates edge -/
theorem minimum_wage_hard_constraint
    (inp : DispatchComplianceInput)
    (h_low : inp.offeredWageYen < inp.regionalMinWageYen) :
    isLegallyFeasibleEdge inp = false := by
  unfold isLegallyFeasibleEdge
  have h_not_ge : ¬ (inp.offeredWageYen ≥ inp.regionalMinWageYen) := Nat.not_le_of_gt h_low
  simp [h_not_ge]

/-- Operator Personalized Weight Update in Fixed-Point Basis Points (10,000 = 1.0000) (INV-LEARN-04) -/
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
