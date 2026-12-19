import Lean

namespace StaffMatchingSpec.FeedbackNoteResolution

inductive Verdict where
  | accept | modify | reject
  deriving DecidableEq, BEq, Repr

inductive Polarity where
  | positive | concern
  deriving DecidableEq, BEq, Repr

inductive Axis where
  | skill | graph | commute | tariff | retention
  deriving DecidableEq, BEq, Repr

def axes : List Axis := [.skill, .graph, .commute, .tariff, .retention]

def Axis.index : Axis → Nat
  | .skill => 0
  | .graph => 1
  | .commute => 2
  | .tariff => 3
  | .retention => 4

def Axis.name : Axis → String
  | .skill => "skill_similarity"
  | .graph => "graph_credential_fit"
  | .commute => "commute_ergonomics"
  | .tariff => "tariff_margin_fit"
  | .retention => "predicted_retention"

def Axis.label : Axis → String
  | .skill => "専門スキル・実務"
  | .graph => "資格・派遣先実績・社風"
  | .commute => "通勤経路・乗換負荷"
  | .tariff => "希望時給・単価条件"
  | .retention => "定着予測・稼働負荷"

theorem feedback_axis_catalog_has_unique_ordered_identities :
    axes.Pairwise (fun left right =>
      left.index < right.index ∧ left.name ≠ right.name ∧ left.label ≠ right.label) := by
  decide

def Axis.keywords : Axis → List String
  | .skill => [
      "スキル", "技術", "実務", "経験", "開発", "言語", "設計", "要件", "即戦力", "未経験",
      "習熟", "フレームワーク", "rust", "python", "typescript", "java", "sql", "sap", "経理",
      "簿記", "貿易", "cad", "看護", "医療", "インフラ", "クラウド", "azure", "aws"]
  | .graph => [
      "資格", "免許", "認定", "実績", "派遣先", "前職", "同業", "業界", "職場", "社風",
      "カルチャー", "チーム", "コミュニケーション", "人柄", "協調", "リーダー", "リピート", "指名"]
  | .commute => [
      "通勤", "駅", "路線", "電車", "満員", "乗換", "乗り換え", "遠い", "近い", "自宅",
      "エリア", "徒歩", "片道", "所要時間", "在宅", "リモート", "テレワーク", "出社", "アクセス"]
  | .tariff => [
      "時給", "単価", "マージン", "給与", "賃金", "予算", "金額", "コスト", "請求", "条件面",
      "希望額", "交渉", "昇給", "交通費"]
  | .retention => [
      "定着", "残業", "シフト", "夜勤", "休日", "離職", "長期", "短期", "継続", "稼働", "36協定",
      "負荷", "体調", "家庭", "育児", "介護", "時短", "ワークライフ", "勤怠", "欠勤", "安定"]

def concernCues : List String := [
  "不足", "不一致", "弱い", "未経験", "浅い", "遠い", "長い", "乗換", "乗り換え", "満員",
  "負担", "負荷", "厳しい", "難しい", "乖離", "超過", "合わない", "懸念", "リスク", "離職",
  "交渉", "見送り", "不可", "ネック", "課題", "時給差", "単価差", "希望時給が高",
  "単価が高", "希望額が高", "残業が多"]

def positiveCues : List String := [
  "合致", "十分", "申し分", "豊富", "高評価", "高い評価", "即戦力", "マッチ", "良好", "近い",
  "駅近", "安心", "安定", "問題なし", "問題ない", "クリア", "満点", "得意", "強み", "適任",
  "最適", "良い", "スムーズ", "予算内", "好印象"]

def contrastBoundaries : List String :=
  ["が、", "だが", "けれど", "けど", "ものの", "一方", "ただし", "ただ、", "しかし"]

def punctuationBoundaries : List String := ["。", "\n", "／", "/"]

theorem feedback_clause_boundary_catalog_is_distinct :
    (contrastBoundaries ++ punctuationBoundaries).Nodup ∧
      (contrastBoundaries ++ punctuationBoundaries).all
        (fun delimiter => !delimiter.isEmpty && delimiter != "｜") = true := by
  decide

def emailPlaceholder := "[メールPIIマスク済]"
def numberPlaceholder := "[番号PIIマスク済]"

def maskEmailToken (token : String) : String × Bool :=
  let mask := token.contains '@' && token.contains '.' && decide (5 ≤ token.utf8ByteSize)
  (if mask then emailPlaceholder else token, mask)

def maskNumberRun (run : String) (digits hyphens : Nat) : String × Bool :=
  let mask : Bool := decide (10 ≤ digits ∧ digits ≤ 13 ∧ hyphens ≤ 3)
  (if mask then numberPlaceholder else run, mask)

theorem feedback_email_mask_iff (token : String) :
    (maskEmailToken token).2 = true ↔
      token.contains '@' = true ∧ token.contains '.' = true ∧ 5 ≤ token.utf8ByteSize := by
  simp [maskEmailToken, Bool.and_eq_true, and_assoc]

theorem feedback_number_mask_iff (run : String) (digits hyphens : Nat) :
    (maskNumberRun run digits hyphens).2 = true ↔
      10 ≤ digits ∧ digits ≤ 13 ∧ hyphens ≤ 3 := by
  simp [maskNumberRun]

theorem feedback_mask_uses_fixed_placeholders (token run : String) (digits hyphens : Nat) :
    ((maskEmailToken token).2 = true → (maskEmailToken token).1 = emailPlaceholder) ∧
      ((maskNumberRun run digits hyphens).2 = true →
        (maskNumberRun run digits hyphens).1 = numberPlaceholder) := by
  exact ⟨fun h => if_pos h, fun h => if_pos h⟩

-- Fixture adapter for Rust whitespace. The Unicode classification implementation is not proved.
private def noteWhitespace (c : Char) : Bool :=
  let n := c.toNat
  decide ((9 ≤ n ∧ n ≤ 13) ∨ n = 0x20 ∨ n = 0x85 ∨ n = 0xA0 ∨ n = 0x1680 ∨
    (0x2000 ≤ n ∧ n ≤ 0x200A) ∨ n = 0x2028 ∨ n = 0x2029 ∨ n = 0x202F ∨
    n = 0x205F ∨ n = 0x3000)

private def whitespaceTokens (line : String) : List String :=
  ((line.map fun c => if noteWhitespace c then ' ' else c).splitOn " ").filter (!·.isEmpty)

private def trimClause (clause : String) : String :=
  String.mk ((((clause.data.dropWhile noteWhitespace).reverse).dropWhile noteWhitespace).reverse)

private def maskNumbers (text : String) (alreadyMasked : Bool) : String × Bool :=
  let flush (output : String) (masked : Bool) (run : String) (digits hyphens : Nat) :=
    let (replacement, hit) := maskNumberRun run digits hyphens
    (output ++ replacement, masked || hit)
  let rec scan (output : String) (masked : Bool) (run : String) (digits hyphens : Nat) :
      List Char → String × Bool
    | [] => flush output masked run digits hyphens
    | c :: rest =>
      if c.isDigit then scan output masked (run.push c) (digits + 1) hyphens rest
      else if c == '-' && digits != 0 then scan output masked (run.push c) digits (hyphens + 1) rest
      else
        let (output, masked) := flush output masked run digits hyphens
        scan (output.push c) masked "" 0 0 rest
  scan "" alreadyMasked "" 0 0 text.data

def sanitizeNote (raw : String) : String × Bool :=
  let lines := (raw.splitOn "\n").map (fun line => (whitespaceTokens line).map maskEmailToken)
  let kept := (lines.filter (!·.isEmpty)).map (fun line => String.intercalate " " (line.map Prod.fst))
  maskNumbers (String.intercalate "\n" kept) (lines.any fun line => line.any Prod.snd)

def desiredPolarity : Verdict → Polarity
  | .accept => .positive
  | .modify | .reject => .concern

def clausePolarity (verdict : Verdict) (concern positive : Bool) : Polarity :=
  match concern, positive with
  | true, false => .concern
  | false, true => .positive
  | _, _ => desiredPolarity verdict

theorem feedback_clause_cues_and_verdict (verdict : Verdict) :
    clausePolarity verdict true false = .concern ∧
      clausePolarity verdict false true = .positive ∧
      clausePolarity verdict false false = desiredPolarity verdict ∧
      clausePolarity verdict true true = desiredPolarity verdict := by
  exact ⟨rfl, rfl, rfl, rfl⟩

private def containsText (haystack needle : String) : Bool :=
  (haystack.splitOn needle).length > 1

private def noteClauses (sanitized : String) : List String :=
  let normalized := (contrastBoundaries ++ punctuationBoundaries).foldl
    (fun text separator => text.replace separator "｜") sanitized
  ((normalized.splitOn "｜").map trimClause).filter (!·.isEmpty)

-- The executable adapter lowercases ASCII. The fixed dictionary uses ASCII and uncased Japanese;
-- executing Rust's full Unicode lowercase algorithm is outside the proof.
def clauseKeywords (axis : Axis) (clause : String) : List String :=
  axis.keywords.filter (containsText clause.toLower)

def detectedPolarity (verdict : Verdict) (clause : String) : Polarity :=
  clausePolarity verdict (concernCues.any (containsText clause)) (positiveCues.any (containsText clause))

theorem feedback_detected_concern_iff (verdict : Verdict) (clause : String) :
    let concern := concernCues.any (containsText clause)
    let positive := positiveCues.any (containsText clause)
    detectedPolarity verdict clause = .concern ↔
      (concern = true ∧ positive = false) ∨ (concern = positive ∧ verdict ≠ .accept) := by
  dsimp only [detectedPolarity]
  generalize (concernCues.any (containsText clause)) = concern
  generalize (positiveCues.any (containsText clause)) = positive
  cases concern <;> cases positive <;> cases verdict <;> decide

private def firstOccurrences : List String → List String
  | [] => []
  | first :: rest => first :: (firstOccurrences rest).filter (fun term => term != first)

private theorem mem_firstOccurrences (term : String) (terms : List String) :
    term ∈ firstOccurrences terms ↔ term ∈ terms := by
  induction terms with
  | nil => rfl
  | cons first rest ih =>
    by_cases h : term = first
    · simp [firstOccurrences, h]
    · simp [firstOccurrences, h, ih]

private theorem nodup_firstOccurrences (terms : List String) : (firstOccurrences terms).Nodup := by
  induction terms with
  | nil => simp [firstOccurrences]
  | cons first rest ih =>
    simpa [firstOccurrences, List.nodup_cons] using
      ih.filter (fun term => term != first)

structure AxisSignal where
  axis : Axis
  polarity : Polarity
  matchedTerms : List String
  deriving DecidableEq, Repr

private def matchingClauses (axis : Axis) (clauses : List String) : List String :=
  clauses.filter (fun clause => !(clauseKeywords axis clause).isEmpty)

def axisSignal (verdict : Verdict) (clauses : List String) (axis : Axis) : Option AxisSignal :=
  let hits := matchingClauses axis clauses
  let terms := firstOccurrences (hits.flatMap (clauseKeywords axis))
  if terms.isEmpty then none
  else
    let concern := hits.any (fun clause => decide (detectedPolarity verdict clause = .concern))
    some ⟨axis, if concern then .concern else .positive, terms⟩

theorem feedback_axis_signal_uses_unique_keywords
    (verdict : Verdict) (clauses : List String) (axis : Axis) (signal : AxisSignal)
    (emitted : axisSignal verdict clauses axis = some signal) :
    signal.axis = axis ∧ signal.matchedTerms ≠ [] ∧ signal.matchedTerms.Nodup ∧
      ∀ term ∈ signal.matchedTerms, term ∈ axis.keywords := by
  unfold axisSignal at emitted
  dsimp only at emitted
  split at emitted
  · contradiction
  next nonempty =>
    injection emitted with same
    subst signal
    refine ⟨rfl, ?_, nodup_firstOccurrences _, ?_⟩
    · intro empty
      exact nonempty (by simpa using empty)
    · intro term member
      obtain ⟨_, _, found⟩ := List.mem_flatMap.mp ((mem_firstOccurrences _ _).mp member)
      exact (List.mem_filter.mp found).1

theorem feedback_matching_concern_dominates
    (verdict : Verdict) (clauses : List String) (axis : Axis) (signal : AxisSignal)
    (emitted : axisSignal verdict clauses axis = some signal) :
    signal.polarity = .concern ↔
      ∃ clause ∈ clauses, clauseKeywords axis clause ≠ [] ∧ detectedPolarity verdict clause = .concern := by
  unfold axisSignal at emitted
  dsimp only at emitted
  split at emitted
  · contradiction
  next =>
    injection emitted with same
    subst signal
    simp [matchingClauses, List.any_eq_true, and_assoc]

def allowedSignals (verdict : Verdict) (clauses : List String) : List AxisSignal :=
  axes.filterMap (axisSignal verdict clauses)

theorem feedback_signals_follow_axis_order (verdict : Verdict) (clauses : List String) :
    (allowedSignals verdict clauses).Pairwise (fun left right => left.axis.index < right.axis.index) := by
  have order := feedback_axis_catalog_has_unique_ordered_identities.imp (fun h => h.1)
  apply order.filterMap
  intro left right lt a ha b hb
  simp only [Option.mem_def] at ha hb
  rw [(feedback_axis_signal_uses_unique_keywords _ _ _ _ ha).1,
    (feedback_axis_signal_uses_unique_keywords _ _ _ _ hb).1]
  exact lt

def signalTag (signal : AxisSignal) : String :=
  signal.axis.label ++ ": " ++ match signal.polarity with
  | .positive => "高評価"
  | .concern => "要調整・懸念"

structure NoteAnalysis where
  sanitizedNote : String
  piiMasked : Bool
  signals : List AxisSignal
  tags : List String
  deriving DecidableEq, Repr

def analyzeNote (raw : String) (verdict : Verdict) : NoteAnalysis :=
  let (sanitized, masked) := sanitizeNote raw
  if sanitized.isEmpty then ⟨sanitized, masked, [], []⟩ else
    let signals := allowedSignals verdict (noteClauses sanitized)
    ⟨sanitized, masked, signals, signals.map signalTag⟩

theorem feedback_signals_only_depend_on_sanitized_text (left right : String) (verdict : Verdict)
    (same : (sanitizeNote left).1 = (sanitizeNote right).1) :
    (analyzeNote left verdict).signals = (analyzeNote right verdict).signals ∧
      (analyzeNote left verdict).tags = (analyzeNote right verdict).tags := by
  by_cases h : (sanitizeNote right).1.isEmpty = true <;> simp [analyzeNote, same, h]

theorem feedback_empty_sanitized_note_has_no_signals (raw : String) (verdict : Verdict)
    (empty : (sanitizeNote raw).1 = "") :
    (analyzeNote raw verdict).signals = [] ∧ (analyzeNote raw verdict).tags = [] := by
  have isEmpty : "".isEmpty = true := by decide
  simp [analyzeNote, empty, isEmpty]

inductive ReasonCode where
  | skillMismatch | cultureFitHigh | priorClientSuccess | commuteTooFar
  | tariffGap | retentionRisk | naturalLanguageAuto
  deriving DecidableEq, BEq, Repr

def explicitAxis : ReasonCode → Option Axis
  | .skillMismatch => some .skill
  | .cultureFitHigh | .priorClientSuccess => some .graph
  | .commuteTooFar => some .commute
  | .tariffGap => some .tariff
  | .retentionRisk => some .retention
  | .naturalLanguageAuto => none

def resolvedAxisReason (verdict : Verdict) : Axis → ReasonCode
  | .skill => .skillMismatch
  | .graph => match verdict with
    | .accept => .priorClientSuccess
    | .modify | .reject => .cultureFitHigh
  | .commute => .commuteTooFar
  | .tariff => .tariffGap
  | .retention => .retentionRisk

theorem feedback_inferred_reason_maps_back_to_axis (verdict : Verdict) (axis : Axis) :
    explicitAxis (resolvedAxisReason verdict axis) = some axis := by
  cases verdict <;> cases axis <;> rfl

private def selectNoteSignal (verdict : Verdict) (signals : List AxisSignal) : Option AxisSignal :=
  (signals.find? (fun signal => decide (signal.polarity = desiredPolarity verdict))).or signals.head?

-- Order the binary64 encodings without doing floating-point arithmetic. This is the key
-- corresponding to Rust's f64::total_cmp, including signed zeros and NaN payloads.
def scoreOrderKey (bits : UInt64) : Nat :=
  let encoding := bits.toNat
  if encoding < 0x8000000000000000 then 0x8000000000000000 + encoding
  else 0xFFFFFFFFFFFFFFFF - encoding

private def fallbackPriority (scores : Axis → UInt64) (axis : Axis) : Nat :=
  5 * scoreOrderKey (scores axis) + axis.index

private def strongestFrom (scores : Axis → UInt64) (best : Axis) : List Axis → Axis
  | [] => best
  | axis :: rest => strongestFrom scores
      (if fallbackPriority scores best ≤ fallbackPriority scores axis then axis else best) rest

def strongestAxis (scores : Axis → UInt64) : Axis :=
  strongestFrom scores .skill axes.tail

private theorem strongestFrom_maximizes (scores : Axis → UInt64) (best candidate : Axis)
    (rest : List Axis) (member : candidate ∈ best :: rest) :
    fallbackPriority scores candidate ≤ fallbackPriority scores (strongestFrom scores best rest) := by
  induction rest generalizing best candidate with
  | nil =>
    have same : candidate = best := by simpa using member
    simp [same, strongestFrom]
  | cons axis rest ih =>
    have bestOrRest := List.mem_cons.mp member
    unfold strongestFrom
    split
    next le =>
      rcases bestOrRest with equal | tail
      · subst candidate
        exact Nat.le_trans le (ih axis axis (by simp))
      · exact ih axis candidate tail
    next notLe =>
      rcases bestOrRest with equal | tail
      · exact ih best candidate (by simp [equal])
      · rcases List.mem_cons.mp tail with equal | tail
        · subst candidate
          exact Nat.le_trans (Nat.le_of_lt (Nat.lt_of_not_ge notLe)) (ih best best (by simp))
        · exact ih best candidate (List.mem_cons_of_mem _ tail)

theorem feedback_fallback_maximizes_score_then_axis (scores : Axis → UInt64) (axis : Axis) :
    scoreOrderKey (scores axis) ≤ scoreOrderKey (scores (strongestAxis scores)) ∧
      (scoreOrderKey (scores axis) = scoreOrderKey (scores (strongestAxis scores)) →
        axis.index ≤ (strongestAxis scores).index) := by
  have member : axis ∈ .skill :: axes.tail := by cases axis <;> simp [axes]
  have priority := strongestFrom_maximizes scores .skill axis axes.tail member
  change fallbackPriority scores axis ≤ fallbackPriority scores (strongestAxis scores) at priority
  have bound (a : Axis) : a.index < 5 := by cases a <;> decide
  have a := bound axis
  have b := bound (strongestAxis scores)
  unfold fallbackPriority at priority
  omega

def resolveIntent (verdict : Verdict) (reason : ReasonCode) (signals : List AxisSignal)
    (scores : Axis → UInt64) : Axis × ReasonCode :=
  match explicitAxis reason with
  | some axis => (axis, reason)
  | none =>
    let axis := ((selectNoteSignal verdict signals).map AxisSignal.axis).getD (strongestAxis scores)
    (axis, resolvedAxisReason verdict axis)

theorem feedback_explicit_reason_overrides_note
    (verdict : Verdict) (reason : ReasonCode) (signals : List AxisSignal) (scores : Axis → UInt64)
    (axis : Axis) (explicit : explicitAxis reason = some axis) :
    resolveIntent verdict reason signals scores = (axis, reason) := by
  simp [resolveIntent, explicit]

theorem feedback_auto_selects_first_preferred_signal
    (verdict : Verdict) (earlier later : List AxisSignal) (signal : AxisSignal) (scores : Axis → UInt64)
    (preferred : signal.polarity = desiredPolarity verdict)
    (first : ∀ prior ∈ earlier, prior.polarity ≠ desiredPolarity verdict) :
    resolveIntent verdict .naturalLanguageAuto (earlier ++ signal :: later) scores =
      (signal.axis, resolvedAxisReason verdict signal.axis) := by
  have h : List.find? (fun s : AxisSignal => decide (s.polarity = desiredPolarity verdict))
      (earlier ++ signal :: later) = some signal := by
    apply List.find?_eq_some_iff_append.mpr
    exact ⟨by simp [preferred], earlier, later, rfl, fun p member => by simp [first p member]⟩
  simp [resolveIntent, explicitAxis, selectNoteSignal, h]

theorem feedback_auto_uses_first_signal_without_preferred
    (verdict : Verdict) (first : AxisSignal) (rest : List AxisSignal) (scores : Axis → UInt64)
    (noPreferred : ∀ signal ∈ first :: rest, signal.polarity ≠ desiredPolarity verdict) :
    resolveIntent verdict .naturalLanguageAuto (first :: rest) scores =
      (first.axis, resolvedAxisReason verdict first.axis) := by
  have h : List.find? (fun s : AxisSignal => decide (s.polarity = desiredPolarity verdict))
      (first :: rest) = none := by
    apply List.find?_eq_none.mpr
    simpa using noPreferred
  have found : selectNoteSignal verdict (first :: rest) = some first := by
    unfold selectNoteSignal
    rw [h]
    rfl
  simp [resolveIntent, explicitAxis, found]

theorem feedback_auto_without_signal_uses_strongest_axis (verdict : Verdict) (scores : Axis → UInt64) :
    resolveIntent verdict .naturalLanguageAuto [] scores =
      (strongestAxis scores, resolvedAxisReason verdict (strongestAxis scores)) := rfl

def evidenceAxes (primary : Axis) (signals : List AxisSignal) : List Axis :=
  primary :: (signals.map AxisSignal.axis).filter (fun axis => decide (axis ≠ primary))

def evidenceTags (primary : Axis) (analysis : NoteAnalysis) : List String :=
  if analysis.tags.isEmpty then ["主評価軸: " ++ primary.label] else analysis.tags

theorem feedback_evidence_tags_follow_structured_signals
    (raw : String) (verdict : Verdict) (primary : Axis) :
    let analysis := analyzeNote raw verdict
    evidenceTags primary analysis =
      if analysis.signals.isEmpty then ["主評価軸: " ++ primary.label]
      else analysis.signals.map signalTag := by
  dsimp only [analyzeNote]
  split
  · rfl
  · cases allowedSignals verdict (noteClauses (sanitizeNote raw).1) <;> rfl

theorem feedback_evidence_keeps_primary_once (primary : Axis) (signals : List AxisSignal) :
    ∃ others, evidenceAxes primary signals = primary :: others ∧ primary ∉ others := by
  refine ⟨_, rfl, ?_⟩
  simp

end StaffMatchingSpec.FeedbackNoteResolution
