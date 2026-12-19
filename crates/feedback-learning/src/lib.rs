#![cfg_attr(all(test, coverage_nightly), feature(coverage_attribute))]

use serde::{Deserialize, Serialize};
use staff_matching_domain::{FeedbackReasonCode, FeedbackVerdict, OperatorWeights, ScoreBreakdown};

use note_lexicon::{
    NOTE_AXIS_KEYWORDS, NOTE_CONCERN_CUES, NOTE_CONTRAST_BOUNDARIES, NOTE_POSITIVE_CUES,
    NOTE_PUNCTUATION_BOUNDARIES,
};

pub const MIN_WEIGHT_BP: u32 = 500;
pub const MAX_WEIGHT_BP: u32 = 3000;
const SCORE_DIRECTION_TOLERANCE: f64 = 1e-12;

/// Exact Lean 4 `updateWeightBp` implementation (`INV-LEARN-04`).
/// For an in-range initial weight:
/// - `Accept` increases weight (up to `MAX_WEIGHT_BP = 3000`)
/// - `Modify` decreases weight by `stepBp / 2` (down to `MIN_WEIGHT_BP = 500`)
/// - `Reject` decreases weight by `stepBp` (down to `MIN_WEIGHT_BP = 500`)
pub fn update_weight_bp(current_bp: u32, verdict: FeedbackVerdict, step_bp: u32) -> u32 {
    match verdict {
        FeedbackVerdict::Accept => current_bp.saturating_add(step_bp).min(MAX_WEIGHT_BP),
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

const AXIS_NAMES: [&str; 5] = [
    "skill_similarity",
    "graph_credential_fit",
    "commute_ergonomics",
    "tariff_margin_fit",
    "predicted_retention",
];

const AXIS_LABELS_JA: [&str; 5] = [
    "専門スキル・実務",
    "資格・派遣先実績・社風",
    "通勤経路・乗換負荷",
    "希望時給・単価条件",
    "定着予測・稼働負荷",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum ClausePolarity {
    Positive,
    Concern,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DetectedAxisSignal {
    pub axis_index: usize,
    pub axis_name: String,
    pub axis_label_ja: String,
    pub polarity: ClausePolarity,
    pub matched_terms: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NaturalLanguageFeedbackAnalysis {
    pub sanitized_note: String,
    pub pii_masked: bool,
    pub signals: Vec<DetectedAxisSignal>,
    pub extracted_tags: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FeedbackUpdateResult {
    pub previous_weights_bp: [u32; 5],
    pub updated_weights_bp: [u32; 5],
    pub previous_score: f64,
    pub updated_score: f64,
    pub targeted_axis_index: usize,
    pub targeted_axis_name: String,
    pub resolved_reason_code: FeedbackReasonCode,
    pub sanitized_note: String,
    pub extracted_axes: Vec<String>,
    pub extracted_tags: Vec<String>,
    pub primary_weight_direction_verified: bool,
    pub score_changed_in_verdict_direction: bool,
    pub weight_update_blocked_by_score_direction: bool,
}

/// Heuristically masks email-like tokens and runs with 10–13 ASCII digits and at most three
/// hyphens. Line breaks preserve feedback clauses; this does not recognize all forms of PII.
pub fn sanitize_operator_note(raw: &str) -> (String, bool) {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return (String::new(), false);
    }

    let mut masked = false;
    let lines: Vec<String> = trimmed
        .lines()
        .map(|line| {
            line.split_whitespace()
                .map(|tok| {
                    if tok.contains('@') && tok.contains('.') && tok.len() >= 5 {
                        masked = true;
                        "[メールPIIマスク済]"
                    } else {
                        tok
                    }
                })
                .collect::<Vec<_>>()
                .join(" ")
        })
        .filter(|line| !line.is_empty())
        .collect();
    let joined = lines.join("\n");

    let mut out = String::with_capacity(joined.len());
    let chars: Vec<char> = joined.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        if chars[i].is_ascii_digit() {
            let start = i;
            let mut digit_count = 0usize;
            let mut hyphen_count = 0usize;
            while i < chars.len() && (chars[i].is_ascii_digit() || chars[i] == '-') {
                if chars[i].is_ascii_digit() {
                    digit_count += 1;
                } else {
                    hyphen_count += 1;
                }
                i += 1;
            }
            if (10..=13).contains(&digit_count) && hyphen_count <= 3 {
                masked = true;
                out.push_str("[番号PIIマスク済]");
            } else {
                for ch in &chars[start..i] {
                    out.push(*ch);
                }
            }
        } else {
            out.push(chars[i]);
            i += 1;
        }
    }

    (out, masked)
}

mod note_lexicon {
    pub(super) const NOTE_CONCERN_CUES: &[&str] = &[
        "不足",
        "不一致",
        "弱い",
        "未経験",
        "浅い",
        "遠い",
        "長い",
        "乗換",
        "乗り換え",
        "満員",
        "負担",
        "負荷",
        "厳しい",
        "難しい",
        "乖離",
        "超過",
        "合わない",
        "懸念",
        "リスク",
        "離職",
        "交渉",
        "見送り",
        "不可",
        "ネック",
        "課題",
        "時給差",
        "単価差",
        "希望時給が高",
        "単価が高",
        "希望額が高",
        "残業が多",
    ];
    pub(super) const NOTE_POSITIVE_CUES: &[&str] = &[
        "合致",
        "十分",
        "申し分",
        "豊富",
        "高評価",
        "高い評価",
        "即戦力",
        "マッチ",
        "良好",
        "近い",
        "駅近",
        "安心",
        "安定",
        "問題なし",
        "問題ない",
        "クリア",
        "満点",
        "得意",
        "強み",
        "適任",
        "最適",
        "良い",
        "スムーズ",
        "予算内",
        "好印象",
    ];

    pub(super) const NOTE_AXIS_KEYWORDS: [&[&str]; 5] = [
        &[
            "スキル",
            "技術",
            "実務",
            "経験",
            "開発",
            "言語",
            "設計",
            "要件",
            "即戦力",
            "未経験",
            "習熟",
            "フレームワーク",
            "rust",
            "python",
            "typescript",
            "java",
            "sql",
            "sap",
            "経理",
            "簿記",
            "貿易",
            "cad",
            "看護",
            "医療",
            "インフラ",
            "クラウド",
            "azure",
            "aws",
        ],
        &[
            "資格",
            "免許",
            "認定",
            "実績",
            "派遣先",
            "前職",
            "同業",
            "業界",
            "職場",
            "社風",
            "カルチャー",
            "チーム",
            "コミュニケーション",
            "人柄",
            "協調",
            "リーダー",
            "リピート",
            "指名",
        ],
        &[
            "通勤",
            "駅",
            "路線",
            "電車",
            "満員",
            "乗換",
            "乗り換え",
            "遠い",
            "近い",
            "自宅",
            "エリア",
            "徒歩",
            "片道",
            "所要時間",
            "在宅",
            "リモート",
            "テレワーク",
            "出社",
            "アクセス",
        ],
        &[
            "時給",
            "単価",
            "マージン",
            "給与",
            "賃金",
            "予算",
            "金額",
            "コスト",
            "請求",
            "条件面",
            "希望額",
            "交渉",
            "昇給",
            "交通費",
        ],
        &[
            "定着",
            "残業",
            "シフト",
            "夜勤",
            "休日",
            "離職",
            "長期",
            "短期",
            "継続",
            "稼働",
            "36協定",
            "負荷",
            "体調",
            "家庭",
            "育児",
            "介護",
            "時短",
            "ワークライフ",
            "勤怠",
            "欠勤",
            "安定",
        ],
    ];

    pub(super) const NOTE_CONTRAST_BOUNDARIES: &[&str] = &[
        "が、",
        "だが",
        "けれど",
        "けど",
        "ものの",
        "一方",
        "ただし",
        "ただ、",
        "しかし",
    ];
    pub(super) const NOTE_PUNCTUATION_BOUNDARIES: [char; 4] = ['。', '\n', '／', '/'];
}

fn detect_clause_polarity(clause: &str, default_verdict: FeedbackVerdict) -> ClausePolarity {
    let has_concern = NOTE_CONCERN_CUES.iter().any(|k| clause.contains(k));
    let has_positive = NOTE_POSITIVE_CUES.iter().any(|k| clause.contains(k));

    if has_concern && !has_positive {
        ClausePolarity::Concern
    } else if has_positive && !has_concern {
        ClausePolarity::Positive
    } else {
        match default_verdict {
            FeedbackVerdict::Accept => ClausePolarity::Positive,
            FeedbackVerdict::Modify | FeedbackVerdict::Reject => ClausePolarity::Concern,
        }
    }
}

/// Analyzes natural-language operator feedback in Japanese/English and extracts 5-axis signals
/// (`[skill, graph, commute, tariff, retention]`) with clause-level polarity.
pub fn analyze_natural_language_feedback(
    note: &str,
    verdict: FeedbackVerdict,
) -> NaturalLanguageFeedbackAnalysis {
    let (sanitized_note, pii_masked) = sanitize_operator_note(note);
    if sanitized_note.is_empty() {
        return NaturalLanguageFeedbackAnalysis {
            sanitized_note,
            pii_masked,
            signals: Vec::new(),
            extracted_tags: Vec::new(),
        };
    }

    let mut normalized = sanitized_note.clone();
    for &boundary in NOTE_CONTRAST_BOUNDARIES {
        normalized = normalized.replace(boundary, "｜");
    }
    let normalized = normalized.replace(NOTE_PUNCTUATION_BOUNDARIES, "｜");

    let mut per_axis: [Option<(ClausePolarity, Vec<String>)>; 5] = [None, None, None, None, None];

    for raw_clause in normalized.split('｜') {
        let clause = raw_clause.trim();
        if clause.is_empty() {
            continue;
        }
        let lower = clause.to_lowercase();
        let polarity = detect_clause_polarity(clause, verdict);

        for (axis_idx, kw_list) in NOTE_AXIS_KEYWORDS.iter().enumerate() {
            let mut matched: Vec<String> = Vec::new();
            for &kw in *kw_list {
                if lower.contains(kw) && !matched.iter().any(|m| m == kw) {
                    matched.push(kw.to_string());
                }
            }
            if !matched.is_empty() {
                match &mut per_axis[axis_idx] {
                    Some((existing_pol, existing_terms)) => {
                        // Concern takes precedence if mentioned again as a blocker
                        if polarity == ClausePolarity::Concern {
                            *existing_pol = ClausePolarity::Concern;
                        }
                        for term in matched {
                            if !existing_terms.contains(&term) {
                                existing_terms.push(term);
                            }
                        }
                    }
                    None => {
                        per_axis[axis_idx] = Some((polarity, matched));
                    }
                }
            }
        }
    }

    let mut signals = Vec::new();
    let mut extracted_tags = Vec::new();
    for (idx, slot) in per_axis.into_iter().enumerate() {
        if let Some((polarity, matched_terms)) = slot {
            let pol_ja = match polarity {
                ClausePolarity::Positive => "高評価",
                ClausePolarity::Concern => "要調整・懸念",
            };
            extracted_tags.push(format!("{}: {}", AXIS_LABELS_JA[idx], pol_ja));
            signals.push(DetectedAxisSignal {
                axis_index: idx,
                axis_name: AXIS_NAMES[idx].to_string(),
                axis_label_ja: AXIS_LABELS_JA[idx].to_string(),
                polarity,
                matched_terms,
            });
        }
    }

    NaturalLanguageFeedbackAnalysis {
        sanitized_note,
        pii_masked,
        signals,
        extracted_tags,
    }
}

fn axis_to_reason_code(axis_idx: usize, verdict: FeedbackVerdict) -> FeedbackReasonCode {
    match axis_idx {
        0 => FeedbackReasonCode::SkillMismatch,
        1 => match verdict {
            FeedbackVerdict::Accept => FeedbackReasonCode::PriorClientSuccess,
            FeedbackVerdict::Modify | FeedbackVerdict::Reject => FeedbackReasonCode::CultureFitHigh,
        },
        2 => FeedbackReasonCode::CommuteTooFar,
        3 => FeedbackReasonCode::TariffGap,
        _ => FeedbackReasonCode::RetentionRisk,
    }
}

fn propose_feedback_weights(
    mut weights: [u32; 5],
    axis: usize,
    verdict: FeedbackVerdict,
    step_bp: u32,
    signals: &[DetectedAxisSignal],
) -> [u32; 5] {
    weights[axis] = update_weight_bp(weights[axis], verdict, step_bp);
    let secondary_step = (step_bp / 2).max(40);
    for sig in signals.iter().filter(|sig| sig.axis_index != axis) {
        let secondary_verdict = match sig.polarity {
            ClausePolarity::Positive => FeedbackVerdict::Accept,
            ClausePolarity::Concern if verdict == FeedbackVerdict::Reject => {
                FeedbackVerdict::Reject
            }
            ClausePolarity::Concern => FeedbackVerdict::Modify,
        };
        weights[sig.axis_index] =
            update_weight_bp(weights[sig.axis_index], secondary_verdict, secondary_step);
    }
    weights
}

/// Maps a reason code + optional natural-language operator note to the 5 feature axes
/// `[skill, graph, commute, tariff, retention]`. The proposed weight changes are applied together
/// only when they move the normalized score of this pair in the verdict direction.
pub fn apply_operator_feedback_with_note(
    weights: &mut OperatorWeights,
    verdict: FeedbackVerdict,
    reason_code: FeedbackReasonCode,
    note: &str,
    step_bp: u32,
    sample_breakdown: &ScoreBreakdown,
) -> FeedbackUpdateResult {
    let prev_weights = weights.weights_bp;
    let prev_score = compute_personalized_score(weights, sample_breakdown);
    let nl = analyze_natural_language_feedback(note, verdict);

    let desired_polarity = match verdict {
        FeedbackVerdict::Accept => ClausePolarity::Positive,
        FeedbackVerdict::Modify | FeedbackVerdict::Reject => ClausePolarity::Concern,
    };

    let (axis_idx, resolved_reason_code) = match reason_code {
        FeedbackReasonCode::SkillMismatch => (0, reason_code),
        FeedbackReasonCode::CultureFitHigh | FeedbackReasonCode::PriorClientSuccess => {
            (1, reason_code)
        }
        FeedbackReasonCode::CommuteTooFar => (2, reason_code),
        FeedbackReasonCode::TariffGap => (3, reason_code),
        FeedbackReasonCode::RetentionRisk => (4, reason_code),
        FeedbackReasonCode::NaturalLanguageAuto => {
            // Without a note signal, the strongest feature cannot move the normalized score
            // against the direction of its weight change.
            if let Some(sig) = nl
                .signals
                .iter()
                .find(|s| s.polarity == desired_polarity)
                .or_else(|| nl.signals.first())
            {
                (sig.axis_index, axis_to_reason_code(sig.axis_index, verdict))
            } else {
                let fallback_idx = sample_breakdown
                    .as_array()
                    .into_iter()
                    .enumerate()
                    .max_by(|a, b| a.1.total_cmp(&b.1))
                    .map(|(idx, _)| idx)
                    .expect("five scoring axes");
                (fallback_idx, axis_to_reason_code(fallback_idx, verdict))
            }
        }
    };

    let axis_name = AXIS_NAMES[axis_idx];
    let mut proposed = weights.clone();
    proposed.weights_bp =
        propose_feedback_weights(prev_weights, axis_idx, verdict, step_bp, &nl.signals);

    let proposed_score = compute_personalized_score(&proposed, sample_breakdown);
    let score_changed_in_verdict_direction = match verdict {
        FeedbackVerdict::Accept => proposed_score - prev_score > SCORE_DIRECTION_TOLERANCE,
        FeedbackVerdict::Modify | FeedbackVerdict::Reject => {
            prev_score - proposed_score > SCORE_DIRECTION_TOLERANCE
        }
    };
    let weight_update_blocked_by_score_direction =
        proposed.weights_bp != prev_weights && !score_changed_in_verdict_direction;
    let updated_score = if score_changed_in_verdict_direction {
        weights.weights_bp = proposed.weights_bp;
        proposed_score
    } else {
        prev_score
    };
    weights.feedback_count += 1;

    let extracted_axes = std::iter::once(axis_idx)
        .chain(
            nl.signals
                .iter()
                .map(|sig| sig.axis_index)
                .filter(|&idx| idx != axis_idx),
        )
        .map(|idx| {
            format!(
                "{} ({}→{}bp)",
                AXIS_NAMES[idx], prev_weights[idx], weights.weights_bp[idx]
            )
        })
        .collect();
    let primary_weight_direction_verified = match verdict {
        FeedbackVerdict::Accept => weights.weights_bp[axis_idx] >= prev_weights[axis_idx],
        FeedbackVerdict::Modify | FeedbackVerdict::Reject => {
            weights.weights_bp[axis_idx] <= prev_weights[axis_idx]
        }
    };

    let mut extracted_tags = nl.extracted_tags;
    if extracted_tags.is_empty() {
        extracted_tags.push(format!("主評価軸: {}", AXIS_LABELS_JA[axis_idx]));
    }

    FeedbackUpdateResult {
        previous_weights_bp: prev_weights,
        updated_weights_bp: weights.weights_bp,
        previous_score: prev_score,
        updated_score,
        targeted_axis_index: axis_idx,
        targeted_axis_name: axis_name.to_string(),
        resolved_reason_code,
        sanitized_note: nl.sanitized_note,
        extracted_axes,
        extracted_tags,
        primary_weight_direction_verified,
        score_changed_in_verdict_direction,
        weight_update_blocked_by_score_direction,
    }
}

/// Maps a reason code to the primary feature axis in `[skill, graph, commute, tariff, retention]`
/// and applies the proposed single-axis weight change subject to the verdict direction check.
pub fn apply_operator_feedback(
    weights: &mut OperatorWeights,
    verdict: FeedbackVerdict,
    reason_code: FeedbackReasonCode,
    step_bp: u32,
    sample_breakdown: &ScoreBreakdown,
) -> FeedbackUpdateResult {
    apply_operator_feedback_with_note(weights, verdict, reason_code, "", step_bp, sample_breakdown)
}

/// Lean 4 unnormalized fixed-point model (`INV-LEARN-04`), not the personalized scorer.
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
#[cfg_attr(coverage_nightly, coverage(off))]
mod tests {
    use super::*;
    use serde::Deserialize;
    use std::fs;
    use std::path::PathBuf;

    const ORACLE_SCORE_EPSILON: f64 = 1e-12;

    #[derive(Debug, Deserialize)]
    struct LeanOracleFile {
        learning_vectors: Vec<LeanFeedbackVector>,
        normalized_learning_vectors: Vec<LeanNormalizedFeedbackVector>,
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

    #[derive(Debug, Deserialize, PartialEq, Eq)]
    #[serde(rename_all = "snake_case")]
    enum ScoreDirection {
        Lower,
        Equal,
        Higher,
    }

    #[derive(Debug, Deserialize)]
    struct LeanNormalizedFeedbackVector {
        case_id: usize,
        #[serde(flatten)]
        input: NormalizedFeedbackInput,
        #[serde(flatten)]
        expected: NormalizedFeedbackExpected,
    }

    #[derive(Debug, Deserialize)]
    struct NormalizedFeedbackInput {
        axis: usize,
        verdict: FeedbackVerdict,
        step_bp: u32,
        weights_bp: [u32; 5],
        features_bp: [u32; 5],
    }

    #[derive(Debug, Deserialize)]
    struct NormalizedFeedbackExpected {
        updated_weights_bp: [u32; 5],
        previous_score_bp_ratio: [u32; 2],
        updated_score_bp_ratio: [u32; 2],
        #[serde(alias = "score_direction")]
        expected_score_direction: ScoreDirection,
    }

    #[derive(Debug, Deserialize)]
    struct BoundaryOracle {
        schema_version: u32,
        cases: Vec<BoundaryCase>,
    }

    #[derive(Debug, Deserialize)]
    #[serde(tag = "domain", rename_all = "snake_case")]
    enum BoundaryCase {
        NormalizedFeedback {
            input: NormalizedFeedbackInput,
            expected: NormalizedFeedbackExpected,
        },
        #[serde(other)]
        Other,
    }

    #[derive(Debug, Deserialize, PartialEq, Eq)]
    #[serde(rename_all = "snake_case")]
    enum BatchSignal {
        None,
        Positive,
        Concern,
    }

    #[derive(Debug, Deserialize)]
    struct BatchOracle {
        schema_version: u32,
        case_count: usize,
        cases: Vec<BatchCase>,
    }

    #[derive(Debug, Deserialize)]
    struct BatchCase {
        case_id: usize,
        #[serde(flatten)]
        input: NormalizedFeedbackInput,
        signals: [BatchSignal; 5],
        proposed_weights_bp: [u32; 5],
        applied_weights_bp: [u32; 5],
        previous_score_bp_ratio: [u32; 2],
        proposed_score_bp_ratio: [u32; 2],
        applied_score_bp_ratio: [u32; 2],
        score_direction: ScoreDirection,
        score_changed_in_verdict_direction: bool,
        weight_update_blocked_by_score_direction: bool,
    }

    #[derive(Debug, Deserialize)]
    struct NoteResolutionOracle {
        schema_version: u32,
        case_count: usize,
        application_count: usize,
        lexicon: NoteLexicon,
        cases: Vec<NoteResolutionCase>,
    }

    #[derive(Debug, Deserialize)]
    struct NoteLexicon {
        axis_keywords: [Vec<String>; 5],
        concern_cues: Vec<String>,
        positive_cues: Vec<String>,
        contrast_boundaries: Vec<String>,
        punctuation_boundaries: Vec<char>,
    }

    #[derive(Debug, Deserialize)]
    struct NoteResolutionCase {
        case_id: usize,
        note: String,
        verdict: FeedbackVerdict,
        score_bits: [u64; 5],
        analysis: serde_json::Value,
        applications: Vec<NoteApplication>,
    }

    #[derive(Debug, Deserialize)]
    struct NoteApplication {
        reason: FeedbackReasonCode,
        targeted_axis_index: usize,
        targeted_axis_name: String,
        resolved_reason_code: FeedbackReasonCode,
        extracted_axes: Vec<usize>,
        extracted_tags: Vec<String>,
    }

    fn sample_from_basis_points(features: [u32; 5]) -> ScoreBreakdown {
        let [skill, graph, commute, tariff, retention] =
            features.map(|bp| f64::from(bp) / 10_000.0);
        ScoreBreakdown {
            skill_similarity: skill,
            graph_credential_fit: graph,
            commute_ergonomics: commute,
            tariff_margin_fit: tariff,
            predicted_retention: retention,
        }
    }

    fn assert_score_ratios(case: usize, scores: impl IntoIterator<Item = (f64, [u32; 2])>) {
        for (actual, [num, den]) in scores {
            let expected = f64::from(num) / (10_000.0 * f64::from(den));
            assert!(
                (actual - expected).abs() <= ORACLE_SCORE_EPSILON,
                "case {case}: expected score {expected}, got {actual}"
            );
        }
    }

    fn measured_score_direction(delta: f64) -> ScoreDirection {
        if delta < -ORACLE_SCORE_EPSILON {
            ScoreDirection::Lower
        } else if delta > ORACLE_SCORE_EPSILON {
            ScoreDirection::Higher
        } else {
            ScoreDirection::Equal
        }
    }

    fn load_lean_oracle() -> LeanOracleFile {
        let mut oracle_path = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        oracle_path.push("../../contracts/lean-oracle-vectors.json");
        let raw = fs::read_to_string(&oracle_path).expect("lean-oracle-vectors.json must exist");
        serde_json::from_str(&raw).expect("valid JSON")
    }

    #[test]
    fn lean4_oracle_feedback_vectors_match_100_percent() {
        let oracle = load_lean_oracle();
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

    fn generated_lean_oracle_path(variable: &str) -> Option<std::ffi::OsString> {
        let path = std::env::var_os(variable);
        assert!(
            path.is_some() || std::env::var_os("STAFFMATCH_REQUIRE_LEAN_ORACLES").is_none(),
            "required generated Lean oracle: set {variable}"
        );
        path
    }

    #[test]
    fn lean4_feedback_note_resolution_matches_masking_and_intent() {
        let Some(path) = generated_lean_oracle_path("STAFFMATCH_FEEDBACK_NOTE_ORACLE_PATH") else {
            return;
        };
        let raw = fs::read_to_string(path).expect("read the generated note-resolution oracle");
        let oracle: NoteResolutionOracle =
            serde_json::from_str(&raw).expect("valid note-resolution oracle JSON");
        assert_eq!(oracle.schema_version, 1);
        assert_eq!(oracle.case_count, 1_728);
        assert_eq!(oracle.cases.len(), oracle.case_count);
        assert_eq!(oracle.application_count, 6_102);
        for (expected, actual) in oracle.lexicon.axis_keywords.iter().zip(NOTE_AXIS_KEYWORDS) {
            assert_eq!(expected, actual);
        }
        assert_eq!(oracle.lexicon.concern_cues, NOTE_CONCERN_CUES);
        assert_eq!(oracle.lexicon.positive_cues, NOTE_POSITIVE_CUES);
        assert_eq!(oracle.lexicon.contrast_boundaries, NOTE_CONTRAST_BOUNDARIES);
        assert_eq!(
            oracle.lexicon.punctuation_boundaries,
            NOTE_PUNCTUATION_BOUNDARIES
        );

        let mut applied = 0;
        for (id, case) in oracle.cases.into_iter().enumerate() {
            assert_eq!(case.case_id, id);
            let (sanitized_note, pii_masked) = sanitize_operator_note(&case.note);
            assert_eq!(sanitized_note, case.analysis["sanitized_note"], "case {id}");
            assert_eq!(pii_masked, case.analysis["pii_masked"], "case {id}");
            let actual = analyze_natural_language_feedback(&case.note, case.verdict);
            assert_eq!(
                serde_json::to_value(actual).expect("serialize structured note analysis"),
                case.analysis,
                "case {id}: structured note analysis"
            );

            let [skill_similarity, graph_credential_fit, commute_ergonomics, tariff_margin_fit, predicted_retention] =
                case.score_bits.map(f64::from_bits);
            let sample = ScoreBreakdown {
                skill_similarity,
                graph_credential_fit,
                commute_ergonomics,
                tariff_margin_fit,
                predicted_retention,
            };
            assert!(!case.applications.is_empty(), "case {id}");
            for expected in case.applications {
                let mut weights =
                    OperatorWeights::default_for("tenant", "operator", "Operator", 90.0);
                let actual = apply_operator_feedback_with_note(
                    &mut weights,
                    case.verdict,
                    expected.reason,
                    &case.note,
                    180,
                    &sample,
                );
                let context = || format!("case {id}: {:?}", expected.reason);
                assert_eq!(actual.sanitized_note, sanitized_note, "{}", context());
                assert_eq!(
                    actual.targeted_axis_index,
                    expected.targeted_axis_index,
                    "{}",
                    context()
                );
                assert_eq!(
                    actual.targeted_axis_name,
                    expected.targeted_axis_name,
                    "{}",
                    context()
                );
                assert_eq!(
                    actual.resolved_reason_code,
                    expected.resolved_reason_code,
                    "{}",
                    context()
                );
                assert_eq!(
                    actual.extracted_tags,
                    expected.extracted_tags,
                    "{}",
                    context()
                );
                let axes: Vec<_> = expected
                    .extracted_axes
                    .iter()
                    .map(|&axis| {
                        format!(
                            "{} ({}→{}bp)",
                            AXIS_NAMES[axis],
                            actual.previous_weights_bp[axis],
                            actual.updated_weights_bp[axis]
                        )
                    })
                    .collect();
                assert_eq!(actual.extracted_axes, axes, "{}", context());
                applied += 1;
            }
        }
        assert_eq!(applied, oracle.application_count);
        println!(
            "Verified {} Lean notes and {applied} Rust intent resolutions",
            oracle.case_count
        );
    }

    #[test]
    fn lean4_normalized_feedback_vectors_match_apply_operator_feedback() {
        let oracle = load_lean_oracle();
        assert_eq!(oracle.normalized_learning_vectors.len(), 12);
        for v in oracle.normalized_learning_vectors {
            verify_normalized_feedback_case(v.case_id, v.input, v.expected);
        }
        if let Some(path) = generated_lean_oracle_path("STAFFMATCH_FEEDBACK_ORACLE_PATH") {
            let raw = fs::read_to_string(path).expect("read the generated boundary oracle");
            let oracle: BoundaryOracle = serde_json::from_str(&raw).expect("valid boundary oracle");
            assert_eq!(oracle.schema_version, 1);
            assert_eq!(oracle.cases.len(), 10_000);
            let mut verified = 0;
            for (case_id, case) in oracle.cases.into_iter().enumerate() {
                if let BoundaryCase::NormalizedFeedback { input, expected } = case {
                    verify_normalized_feedback_case(case_id, input, expected);
                    verified += 1;
                }
            }
            assert!(
                verified >= 5_000,
                "only {verified} normalized feedback cases"
            );
            println!("Verified {verified} generated Lean normalized feedback cases against Rust");
        }
    }

    fn verify_normalized_feedback_case(
        case: usize,
        input: NormalizedFeedbackInput,
        expected: NormalizedFeedbackExpected,
    ) {
        let reason = [
            FeedbackReasonCode::SkillMismatch,
            FeedbackReasonCode::PriorClientSuccess,
            FeedbackReasonCode::CommuteTooFar,
            FeedbackReasonCode::TariffGap,
            FeedbackReasonCode::RetentionRisk,
        ][input.axis];
        let sample = sample_from_basis_points(input.features_bp);
        let mut weights = OperatorWeights::default_for("tenant", "operator", "Operator", 90.0);
        weights.weights_bp = input.weights_bp;
        let mut proposed = weights.clone();
        proposed.weights_bp[input.axis] = update_weight_bp(
            proposed.weights_bp[input.axis],
            input.verdict,
            input.step_bp,
        );
        assert_eq!(
            proposed.weights_bp, expected.updated_weights_bp,
            "case {case}"
        );
        let proposed_score = compute_personalized_score(&proposed, &sample);
        let expected_move = matches!(
            (input.verdict, &expected.expected_score_direction),
            (FeedbackVerdict::Accept, ScoreDirection::Higher)
                | (
                    FeedbackVerdict::Modify | FeedbackVerdict::Reject,
                    ScoreDirection::Lower
                )
        );
        let expected_applied = if expected_move {
            expected.updated_weights_bp
        } else {
            input.weights_bp
        };
        let update =
            apply_operator_feedback(&mut weights, input.verdict, reason, input.step_bp, &sample);

        assert_eq!(update.targeted_axis_index, input.axis, "case {case}");
        assert_eq!(update.previous_weights_bp, input.weights_bp, "case {case}");
        assert_eq!(update.updated_weights_bp, expected_applied, "case {case}");
        assert_eq!(weights.weights_bp, expected_applied, "case {case}");
        assert!(update.primary_weight_direction_verified, "case {case}");
        assert_score_ratios(
            case,
            [
                (update.previous_score, expected.previous_score_bp_ratio),
                (proposed_score, expected.updated_score_bp_ratio),
            ],
        );
        assert_eq!(
            measured_score_direction(proposed_score - update.previous_score),
            expected.expected_score_direction,
            "case {case}"
        );
        assert_eq!(
            update.score_changed_in_verdict_direction, expected_move,
            "case {case}"
        );
        assert_eq!(
            update.weight_update_blocked_by_score_direction,
            !expected_move && input.weights_bp != expected.updated_weights_bp,
            "case {case}"
        );
        assert_eq!(
            update.updated_score,
            if expected_move {
                proposed_score
            } else {
                update.previous_score
            },
            "case {case}"
        );
    }

    fn verify_feedback_batch_case(v: BatchCase) {
        let BatchCase {
            case_id,
            input,
            signals,
            ..
        } = v;
        const AXIS_WORDS: [&str; 5] = ["スキル", "資格", "通勤", "単価", "定着"];
        let note = signals
            .iter()
            .zip(AXIS_WORDS)
            .filter_map(|(signal, word)| match signal {
                BatchSignal::None => None,
                BatchSignal::Positive => Some(format!("{word}は十分")),
                BatchSignal::Concern => Some(format!("{word}は懸念")),
            })
            .collect::<Vec<_>>()
            .join("。");
        let parsed = analyze_natural_language_feedback(&note, input.verdict);
        let mut resolved = [const { BatchSignal::None }; 5];
        for sig in &parsed.signals {
            resolved[sig.axis_index] = match sig.polarity {
                ClausePolarity::Positive => BatchSignal::Positive,
                ClausePolarity::Concern => BatchSignal::Concern,
            };
        }
        assert_eq!(resolved, signals, "case {case_id}: resolved note signals");

        let sample = sample_from_basis_points(input.features_bp);
        let mut weights = OperatorWeights::default_for("tenant", "operator", "Operator", 90.0);
        weights.weights_bp = input.weights_bp;
        let proposed = OperatorWeights {
            weights_bp: propose_feedback_weights(
                weights.weights_bp,
                input.axis,
                input.verdict,
                input.step_bp,
                &parsed.signals,
            ),
            ..weights.clone()
        };
        assert_eq!(
            proposed.weights_bp, v.proposed_weights_bp,
            "case {case_id}: proposal"
        );
        let proposed_score = compute_personalized_score(&proposed, &sample);
        let update = apply_operator_feedback_with_note(
            &mut weights,
            input.verdict,
            axis_to_reason_code(input.axis, input.verdict),
            &note,
            input.step_bp,
            &sample,
        );
        assert_eq!(update.targeted_axis_index, input.axis, "case {case_id}");
        assert_eq!(weights.weights_bp, v.applied_weights_bp, "case {case_id}");
        assert_eq!(weights.feedback_count, 1, "case {case_id}");
        assert_eq!(
            update.score_changed_in_verdict_direction, v.score_changed_in_verdict_direction,
            "case {case_id}: application decision"
        );
        assert_eq!(
            update.weight_update_blocked_by_score_direction,
            v.weight_update_blocked_by_score_direction,
            "case {case_id}: blocked proposal"
        );
        assert_score_ratios(
            case_id,
            [
                (update.previous_score, v.previous_score_bp_ratio),
                (proposed_score, v.proposed_score_bp_ratio),
                (update.updated_score, v.applied_score_bp_ratio),
            ],
        );
        assert_eq!(
            measured_score_direction(proposed_score - update.previous_score),
            v.score_direction,
            "case {case_id}: proposal direction"
        );
    }

    #[test]
    fn reversed_feedback_does_not_change_weights_but_still_records_evidence() {
        let mut weights = OperatorWeights::default_for("tenant", "operator", "Operator", 90.0);
        let sample = ScoreBreakdown {
            skill_similarity: 0.2,
            graph_credential_fit: 0.8,
            commute_ergonomics: 0.8,
            tariff_margin_fit: 0.8,
            predicted_retention: 0.8,
        };
        let update = apply_operator_feedback_with_note(
            &mut weights,
            FeedbackVerdict::Accept,
            FeedbackReasonCode::NaturalLanguageAuto,
            "Rustの実務経験が十分",
            180,
            &sample,
        );
        assert!(update.primary_weight_direction_verified);
        assert!(update.weight_update_blocked_by_score_direction);
        assert!(!update.score_changed_in_verdict_direction);
        assert_eq!(update.updated_score, update.previous_score);
        assert_eq!(weights.weights_bp, [1500; 5]);
        assert_eq!(weights.feedback_count, 1);
        assert_eq!(update.sanitized_note, "Rustの実務経験が十分");
        assert_eq!(update.extracted_axes, ["skill_similarity (1500→1500bp)"]);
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
            commute_ergonomics: 0.93,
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
        assert!(res_accept.primary_weight_direction_verified);
        assert_eq!(res_accept.updated_weights_bp[1], 1680);

        let res_reject = apply_operator_feedback(
            &mut weights,
            FeedbackVerdict::Reject,
            FeedbackReasonCode::CommuteTooFar,
            200,
            &sample,
        );
        assert!(res_reject.primary_weight_direction_verified);
        assert_eq!(res_reject.updated_weights_bp[2], 1300);
    }

    #[test]
    fn natural_language_feedback_extracts_multi_axis_signals_and_masks_pii() {
        let mut weights = OperatorWeights::default_for(
            "11111111-1111-1111-1111-111111111111",
            "op-a",
            "佐藤 美咲",
            94.2,
        );
        let sample = ScoreBreakdown {
            skill_similarity: 0.70,
            graph_credential_fit: 0.62,
            commute_ergonomics: 0.88,
            tariff_margin_fit: 0.94,
            predicted_retention: 0.68,
        };

        // Contrastive Japanese feedback: positive on Rust/Azure skill, concern on commute & hourly pay,
        // plus accidental raw phone/email that must be scrubbed.
        let note = "RustとAzureの実務経験は申し分ないが、渋谷まで乗換2回で通勤時間が長く希望時給3400円も予算超過。連絡先 090-3812-5678 taro@example.jp";
        let res = apply_operator_feedback_with_note(
            &mut weights,
            FeedbackVerdict::Modify,
            FeedbackReasonCode::NaturalLanguageAuto,
            note,
            180,
            &sample,
        );

        assert!(res.primary_weight_direction_verified);
        assert!(res.updated_score < res.previous_score);
        // Commute or tariff concern inferred automatically as primary axis
        assert!(
            res.targeted_axis_index == 2 || res.targeted_axis_index == 3,
            "expected commute (2) or tariff (3) as primary concern axis, got {}",
            res.targeted_axis_index
        );
        // Skill axis (0) received positive secondary reinforcement (> 1500)
        assert!(
            res.updated_weights_bp[0] > 1500,
            "expected skill axis to increase from positive clause, got {}",
            res.updated_weights_bp[0]
        );
        // Commute (2) and tariff (3) both decreased (< 1500)
        assert!(res.updated_weights_bp[2] < 1500);
        assert!(res.updated_weights_bp[3] < 1500);
        // Accidental phone & email masked while 3400円 and 2回 remain intact
        assert!(!res.sanitized_note.contains("090-3812-5678"));
        assert!(!res.sanitized_note.contains("taro@example.jp"));
        assert!(res.sanitized_note.contains("3400円"));
        assert!(res.sanitized_note.contains("乗換2回"));
        assert!(res.extracted_tags.len() >= 3);

        if let Some(path) = generated_lean_oracle_path("STAFFMATCH_FEEDBACK_BATCH_ORACLE_PATH") {
            let raw = fs::read_to_string(path).expect("read the generated batch oracle");
            let oracle: BatchOracle = serde_json::from_str(&raw).expect("valid batch oracle");
            assert_eq!(oracle.schema_version, 1);
            assert_eq!(oracle.case_count, 6_480);
            assert_eq!(oracle.cases.len(), oracle.case_count);
            for (id, vector) in oracle.cases.into_iter().enumerate() {
                assert_eq!(vector.case_id, id);
                verify_feedback_batch_case(vector);
            }
            println!(
                "Verified {} Lean feedback batches against Rust",
                oracle.case_count
            );
        }
    }

    #[test]
    fn multiline_feedback_keeps_positive_and_concern_clauses_separate() {
        let mut weights = OperatorWeights::default_for("tenant", "operator", "Operator", 90.0);
        let sample = ScoreBreakdown {
            skill_similarity: 0.9,
            graph_credential_fit: 0.8,
            commute_ergonomics: 0.4,
            tariff_margin_fit: 0.8,
            predicted_retention: 0.8,
        };
        let result = apply_operator_feedback_with_note(
            &mut weights,
            FeedbackVerdict::Reject,
            FeedbackReasonCode::NaturalLanguageAuto,
            "Azureの経験が十分\r\n駅が近い\r\n通勤時間が長い staff@example.test",
            180,
            &sample,
        );

        assert_eq!(result.targeted_axis_index, 2);
        assert!(result.weight_update_blocked_by_score_direction);
        assert_eq!(result.updated_weights_bp, [1500; 5]);
        assert_eq!(result.extracted_axes.len(), 2);
        assert!(!result.sanitized_note.contains("staff@example.test"));
    }

    #[test]
    fn strongest_axis_is_used_only_when_no_note_signal_matches() {
        let sample = ScoreBreakdown {
            skill_similarity: 0.5,
            graph_credential_fit: 0.9,
            commute_ergonomics: 0.4,
            tariff_margin_fit: 0.2,
            predicted_retention: 0.7,
        };
        for (verdict, note, expected_reason, expected_weights) in [
            (
                FeedbackVerdict::Accept,
                "",
                FeedbackReasonCode::PriorClientSuccess,
                [1500, 1700, 1500, 1500, 1500],
            ),
            (
                FeedbackVerdict::Modify,
                "コメントなし",
                FeedbackReasonCode::CultureFitHigh,
                [1500, 1400, 1500, 1500, 1500],
            ),
            (
                FeedbackVerdict::Reject,
                "希望時給が高い",
                FeedbackReasonCode::TariffGap,
                [1500; 5],
            ),
        ] {
            let mut weights = OperatorWeights::default_for("tenant", "operator", "Operator", 90.0);
            let result = apply_operator_feedback_with_note(
                &mut weights,
                verdict,
                FeedbackReasonCode::NaturalLanguageAuto,
                note,
                200,
                &sample,
            );
            assert_eq!(result.resolved_reason_code, expected_reason);
            assert_eq!(result.updated_weights_bp, expected_weights);
        }
    }

    #[test]
    fn repeated_axis_preserves_blockers_and_deduplicates_matched_terms() {
        let analysis = analyze_natural_language_feedback(
            "通勤は近い。通勤は負担。。駅は近い。社風について",
            FeedbackVerdict::Accept,
        );
        let [culture, commute] = analysis.signals.as_slice() else {
            panic!(
                "expected culture and commute signals: {:?}",
                analysis.signals
            );
        };
        assert_eq!(
            (culture.axis_index, culture.polarity),
            (1, ClausePolarity::Positive)
        );
        assert_eq!(
            (commute.axis_index, commute.polarity),
            (2, ClausePolarity::Concern)
        );
        assert_eq!(commute.matched_terms, ["通勤", "近い", "駅"]);
    }

    #[test]
    fn extreme_feedback_steps_still_respect_the_weight_limits() {
        let step = u32::MAX;
        assert_eq!(
            update_weight_bp(1500, FeedbackVerdict::Accept, step),
            MAX_WEIGHT_BP
        );
        assert_eq!(
            update_weight_bp(1500, FeedbackVerdict::Modify, step),
            MIN_WEIGHT_BP
        );
        assert_eq!(
            update_weight_bp(1500, FeedbackVerdict::Reject, step),
            MIN_WEIGHT_BP
        );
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

            #[test]
            fn prop_natural_language_feedback_preserves_bounds_and_score_direction(
                w0 in MIN_WEIGHT_BP..=MAX_WEIGHT_BP,
                w1 in MIN_WEIGHT_BP..=MAX_WEIGHT_BP,
                w2 in MIN_WEIGHT_BP..=MAX_WEIGHT_BP,
                w3 in MIN_WEIGHT_BP..=MAX_WEIGHT_BP,
                w4 in MIN_WEIGHT_BP..=MAX_WEIGHT_BP,
                step_bp in 40u32..=600,
                verdict_idx in 0usize..3,
                features in proptest::array::uniform5(0u16..=10_000),
                note in prop_oneof![
                    Just("Rustの実務経験が十分。ただし遠い通勤と時給の乖離が懸念".to_owned()),
                    Just("資格が十分だが離職のリスクあり".to_owned()),
                    ".*",
                ],
            ) {
                let mut weights = OperatorWeights {
                    tenant_id: "11111111-1111-1111-1111-111111111111".into(),
                    operator_id: "op-prop".into(),
                    operator_name: "Prop Operator".into(),
                    weights_bp: [w0, w1, w2, w3, w4],
                    feedback_count: 0,
                    historical_6m_retention_pct: 90.0,
                };
                let verdict = match verdict_idx {
                    0 => FeedbackVerdict::Accept,
                    1 => FeedbackVerdict::Modify,
                    _ => FeedbackVerdict::Reject,
                };
                let [skill, graph, commute, tariff, retention] =
                    features.map(|bp| f64::from(bp) / 10_000.0);
                let sample = ScoreBreakdown {
                    skill_similarity: skill,
                    graph_credential_fit: graph,
                    commute_ergonomics: commute,
                    tariff_margin_fit: tariff,
                    predicted_retention: retention,
                };
                let res = apply_operator_feedback_with_note(
                    &mut weights,
                    verdict,
                    FeedbackReasonCode::NaturalLanguageAuto,
                    &note,
                    step_bp,
                    &sample,
                );
                prop_assert!(res.primary_weight_direction_verified);
                prop_assert_eq!(res.updated_score, compute_personalized_score(&weights, &sample));
                if res.updated_weights_bp != res.previous_weights_bp {
                    prop_assert!(res.score_changed_in_verdict_direction);
                    match verdict {
                        FeedbackVerdict::Accept => prop_assert!(res.updated_score > res.previous_score),
                        FeedbackVerdict::Modify | FeedbackVerdict::Reject => {
                            prop_assert!(res.updated_score < res.previous_score);
                        }
                    }
                } else {
                    prop_assert_eq!(res.updated_score, res.previous_score);
                }
                for w in res.updated_weights_bp {
                    prop_assert!((MIN_WEIGHT_BP..=MAX_WEIGHT_BP).contains(&w));
                }
            }
        }
    }
}
