use serde::{Deserialize, Serialize};
use staff_matching_domain::{FeedbackReasonCode, FeedbackVerdict, OperatorWeights, ScoreBreakdown};

pub const MIN_WEIGHT_BP: u32 = 500;
pub const MAX_WEIGHT_BP: u32 = 3000;

/// Exact Lean 4 `updateWeightBp` implementation (`INV-LEARN-04`).
/// Proven monotone in `StaffMatchingSpec/LaborLawAndMatching.lean`:
/// - `Accept` increases weight (up to `MAX_WEIGHT_BP = 3000`)
/// - `Modify` decreases weight by `stepBp / 2` (down to `MIN_WEIGHT_BP = 500`)
/// - `Reject` decreases weight by `stepBp` (down to `MIN_WEIGHT_BP = 500`)
pub fn update_weight_bp(current_bp: u32, verdict: FeedbackVerdict, step_bp: u32) -> u32 {
    match verdict {
        FeedbackVerdict::Accept => (current_bp + step_bp).min(MAX_WEIGHT_BP),
        FeedbackVerdict::Modify => current_bp.saturating_sub(step_bp / 2).max(MIN_WEIGHT_BP),
        FeedbackVerdict::Reject => current_bp.saturating_sub(step_bp).max(MIN_WEIGHT_BP),
    }
}

/// Computes the personalized score in `[0.0, 1.0]` for a candidate-job pair using operator weights.
pub fn compute_personalized_score(weights: &OperatorWeights, breakdown: &ScoreBreakdown) -> f64 {
    let norm = weights.normalized_weights();
    let feats = breakdown.as_array();
    let score: f64 = norm.iter().zip(feats.iter()).map(|(w, f)| w * f).sum();
    score.clamp(0.0, 1.0)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FeedbackUpdateResult {
    pub previous_weights_bp: [u32; 5],
    pub updated_weights_bp: [u32; 5],
    pub previous_score: f64,
    pub updated_score: f64,
    pub targeted_axis_index: usize,
    pub targeted_axis_name: String,
    pub monotone_verified: bool,
}

/// Maps a reason code to the primary feature axis in `[skill, graph, commute, tariff, retention]`
/// and applies the Lean 4–verified weight update (`INV-LEARN-04`).
pub fn apply_operator_feedback(
    weights: &mut OperatorWeights,
    verdict: FeedbackVerdict,
    reason_code: FeedbackReasonCode,
    step_bp: u32,
    sample_breakdown: &ScoreBreakdown,
) -> FeedbackUpdateResult {
    let prev_weights = weights.weights_bp;
    let prev_score = compute_personalized_score(weights, sample_breakdown);

    let (axis_idx, axis_name) = match reason_code {
        FeedbackReasonCode::SkillMismatch => (0, "skill_similarity"),
        FeedbackReasonCode::CultureFitHigh | FeedbackReasonCode::PriorClientSuccess => {
            (1, "graph_credential_fit")
        }
        FeedbackReasonCode::CommuteTooFar => (2, "commute_ergonomics"),
        FeedbackReasonCode::TariffGap => (3, "tariff_margin_fit"),
        FeedbackReasonCode::RetentionRisk => (4, "predicted_retention"),
    };

    weights.weights_bp[axis_idx] = update_weight_bp(weights.weights_bp[axis_idx], verdict, step_bp);
    weights.feedback_count += 1;

    let updated_score = compute_personalized_score(weights, sample_breakdown);
    let monotone_verified = match verdict {
        FeedbackVerdict::Accept => weights.weights_bp[axis_idx] >= prev_weights[axis_idx],
        FeedbackVerdict::Modify | FeedbackVerdict::Reject => {
            weights.weights_bp[axis_idx] <= prev_weights[axis_idx]
        }
    };

    FeedbackUpdateResult {
        previous_weights_bp: prev_weights,
        updated_weights_bp: weights.weights_bp,
        previous_score: prev_score,
        updated_score,
        targeted_axis_index: axis_idx,
        targeted_axis_name: axis_name.to_string(),
        monotone_verified,
    }
}

/// Exact Lean 4 fixed-point functions from `LaborLawAndMatching.lean` (`INV-LEARN-04`).
pub fn score_with_weight(w_bp: i64, feature_bp: i64) -> i64 {
    w_bp * feature_bp
}

pub fn update_weight_positive(w_bp: i64, eta_bp: i64, feature_bp: i64) -> i64 {
    w_bp + eta_bp * feature_bp
}

pub fn update_weight_negative(w_bp: i64, eta_bp: i64, feature_bp: i64) -> i64 {
    w_bp - eta_bp * feature_bp
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde::Deserialize;
    use std::fs;
    use std::path::PathBuf;

    #[derive(Debug, Deserialize)]
    struct LeanOracleFile {
        learning_vectors: Vec<LeanFeedbackVector>,
    }

    #[derive(Debug, Deserialize)]
    struct LeanFeedbackVector {
        w_bp: i64,
        eta_bp: i64,
        feature_bp: i64,
        base_score: i64,
        pos_weight_bp: i64,
        pos_score: i64,
        neg_weight_bp: i64,
        neg_score: i64,
    }

    #[test]
    fn lean4_oracle_feedback_vectors_match_100_percent() {
        let mut oracle_path = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        oracle_path.push("../../contracts/lean-oracle-vectors.json");
        let raw = fs::read_to_string(&oracle_path).expect("lean-oracle-vectors.json must exist");
        let oracle: LeanOracleFile = serde_json::from_str(&raw).expect("valid JSON");

        assert_eq!(oracle.learning_vectors.len(), 18);
        for v in oracle.learning_vectors {
            let base = score_with_weight(v.w_bp, v.feature_bp);
            let w_pos = update_weight_positive(v.w_bp, v.eta_bp, v.feature_bp);
            let s_pos = score_with_weight(w_pos, v.feature_bp);
            let w_neg = update_weight_negative(v.w_bp, v.eta_bp, v.feature_bp);
            let s_neg = score_with_weight(w_neg, v.feature_bp);

            assert_eq!(base, v.base_score);
            assert_eq!(w_pos, v.pos_weight_bp);
            assert_eq!(s_pos, v.pos_score);
            assert_eq!(w_neg, v.neg_weight_bp);
            assert_eq!(s_neg, v.neg_score);
            // Strictly monotone: s_neg < base < s_pos
            assert!(s_neg < base && base < s_pos);
        }
    }

    #[test]
    fn operator_feedback_shifts_axis_monotonically() {
        let mut weights = OperatorWeights::default_for(
            "11111111-1111-1111-1111-111111111111",
            "op-a",
            "佐藤 美咲",
            94.2,
        );
        let sample = ScoreBreakdown {
            skill_similarity: 0.90,
            graph_credential_fit: 0.95,
            commute_ergonomics: 0.65,
            tariff_margin_fit: 0.70,
            predicted_retention: 0.92,
        };

        let res_accept = apply_operator_feedback(
            &mut weights,
            FeedbackVerdict::Accept,
            FeedbackReasonCode::PriorClientSuccess,
            180,
            &sample,
        );
        assert!(res_accept.monotone_verified);
        assert_eq!(res_accept.updated_weights_bp[1], 1680);

        let res_reject = apply_operator_feedback(
            &mut weights,
            FeedbackVerdict::Reject,
            FeedbackReasonCode::CommuteTooFar,
            200,
            &sample,
        );
        assert!(res_reject.monotone_verified);
        assert_eq!(res_reject.updated_weights_bp[2], 1300);
    }

    mod proptests {
        use super::*;
        use proptest::prelude::*;

        proptest! {
            #[test]
            fn prop_lean4_monotone_shift_positive_and_negative(
                w_bp in -100_000i64..=100_000,
                eta_bp in 1i64..=10_000,
                feature_bp in 1i64..=10_000,
            ) {
                let base = score_with_weight(w_bp, feature_bp);
                let pos_w = update_weight_positive(w_bp, eta_bp, feature_bp);
                let neg_w = update_weight_negative(w_bp, eta_bp, feature_bp);
                let pos_s = score_with_weight(pos_w, feature_bp);
                let neg_s = score_with_weight(neg_w, feature_bp);

                // Theorem 4 & 4b: feedback_monotone_shift_positive / feedback_monotone_shift_negative
                prop_assert!(neg_s < base);
                prop_assert!(base < pos_s);
            }

            #[test]
            fn prop_update_weight_bp_stays_within_bounds_and_monotone(
                current_bp in MIN_WEIGHT_BP..=MAX_WEIGHT_BP,
                step_bp in 1u32..=2_000,
            ) {
                let w_accept = update_weight_bp(current_bp, FeedbackVerdict::Accept, step_bp);
                let w_modify = update_weight_bp(current_bp, FeedbackVerdict::Modify, step_bp);
                let w_reject = update_weight_bp(current_bp, FeedbackVerdict::Reject, step_bp);

                prop_assert!((MIN_WEIGHT_BP..=MAX_WEIGHT_BP).contains(&w_accept));
                prop_assert!((MIN_WEIGHT_BP..=MAX_WEIGHT_BP).contains(&w_modify));
                prop_assert!((MIN_WEIGHT_BP..=MAX_WEIGHT_BP).contains(&w_reject));

                prop_assert!(w_accept >= current_bp);
                prop_assert!(w_modify <= current_bp);
                prop_assert!(w_reject <= w_modify);
            }
        }
    }
}
