import StaffMatchingSpec.FeedbackNoteResolution
import Lean.Data.Json

namespace FeedbackNoteOracle

open Lean (Json toJson)
open StaffMatchingSpec.FeedbackNoteResolution

private def verdictName : Verdict → String
  | .accept => "ACCEPT"
  | .modify => "MODIFY"
  | .reject => "REJECT"

private def polarityName : Polarity → String
  | .positive => "POSITIVE"
  | .concern => "CONCERN"

private def reasonName : ReasonCode → String
  | .skillMismatch => "SKILL_MISMATCH"
  | .cultureFitHigh => "CULTURE_FIT_HIGH"
  | .priorClientSuccess => "PRIOR_CLIENT_SUCCESS"
  | .commuteTooFar => "COMMUTE_TOO_FAR"
  | .tariffGap => "TARIFF_GAP"
  | .retentionRisk => "RETENTION_RISK"
  | .naturalLanguageAuto => "NATURAL_LANGUAGE_AUTO"

private def verdicts : List Verdict := [.accept, .modify, .reject]

private def reasons : List ReasonCode :=
  [.naturalLanguageAuto, .skillMismatch, .cultureFitHigh, .priorClientSuccess,
    .commuteTooFar, .tariffGap, .retentionRisk]

private def defaultScores : Array UInt64 :=
  #[0x3fe8000000000000, 0x3fd0000000000000, 0x3fe0000000000000, 0, 0x3ff0000000000000]

private structure Fixture where
  note : String
  scores : Array UInt64 := defaultScores
  reasons : List ReasonCode := [.naturalLanguageAuto]

private def combinations (options : List α) : Nat → List (List α)
  | 0 => [[]]
  | n + 1 => options.flatMap fun option => (combinations options n).map (option :: ·)

private def axisSignalFixtures : List Fixture :=
  let representatives := ["スキル", "資格", "通勤", "単価", "定着"]
  (combinations [none, some Polarity.positive, some .concern] 5).map fun states =>
    let clauses := (representatives.zip states).filterMap fun (word, state) =>
      state.map fun polarity => word ++ (if polarity == .positive then "は十分" else "は不足")
    { note := String.intercalate "。" clauses.reverse, reasons := reasons }

private def lexicalFixtures : List String :=
  (axes.flatMap Axis.keywords).map String.toUpper ++
    ((positiveCues ++ concernCues).map ("スキル " ++ ·)) ++
    ((contrastBoundaries ++ punctuationBoundaries ++ ["｜"]).map
      (fun boundary => "スキル十分" ++ boundary ++ "資格懸念")) ++
    [
      "スキル十分 不足", "スキル不足 十分", "スキル", "十分", "課題",
      "スキル十分。技術懸念。実務十分", "技術懸念。スキル十分",
      "AZURE。AWS RUST AZURE。SQL RUST。TYPESCRIPT JAVA", "RUST RUST SKILL",
      "経験未経験", "ＪＡＶＡ", "連絡事項", "スキル十分。懸念", "懸念。スキル十分",
      "。｜/資格十分／｜。", "スキル十分，資格懸念", "スキル十分\r資格懸念",
      "スキル十分\r\n資格懸念", "資格十分 / 資格懸念 / スキル十分",
      "定着十分・通勤十分・資格十分・スキル十分・賃金十分", "スキルは十分だが資格が、ただし通勤は懸念",
      "Ｐｙｔｈｏｎ Ｋ K ＡＷＳ PYTHON ＳＱＬ"
    ]

private def maskFixtures : List String :=
  let digitsAndHyphens := [0, 1, 9, 10, 11, 12, 13, 14, 15].flatMap fun digits =>
    [0, 1, 2, 3, 4, 5].map fun hyphens =>
      let part := String.mk (List.replicate (digits / 2) '7')
      let separator := String.mk (List.replicate hyphens '-')
      let rest := String.mk (List.replicate (digits - digits / 2) '9')
      s!"a{part}{separator}{rest}b"
  let spaceClasses := [9, 10, 11, 12, 13, 32, 0x85, 0xA0, 0x1680] ++
    (List.range 11).map (0x2000 + ·) ++
    [0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0x1C, 0x1D, 0x1E, 0x1F, 0x180E, 0x200B, 0xFEFF]
  let spaceCases := spaceClasses.map fun cp =>
    let space := String.singleton (Char.ofNat cp)
    s!"{space}スキル十分{space}資格懸念{space} rust@example.test{space}"
  digitsAndHyphens ++ spaceCases ++ [
    "", " \r\n \t\n\n", "\t \n文章なし \r\n\n   補足  \t\n",
    "a@.x a@.xy a.bcd abc@d @.é @.あ ＠.abc a@。abc @...x",
    "s@example.test 090-1234-5678", "rust@example.test", "資格1234567890@p.test/通勤",
    "Rust連絡先rust@example.test。経験", "スキル十分   通勤@example.test / 定着懸念",
    "[メールPIIマスク済] [番号PIIマスク済]", "090-1234-5678",
    "note:(9012345678),9012345678901。-9012345678---後",
    "9012345678---- +9012345678---- 9012345678- 12345 12345",
    "０９０-１２３４-５６７８ 090‐1234‐5678 090ー1234ー5678 ١٢٣٤٥٦٧٨٩٠",
    "x1234567890-\n-1234567890x 999@.1234567890",
    "12-3456-7890-123 1234-5-67-89-0 12345678901234 0901234567.8912345678",
    "給与3400円 乗換2回 36協定 090-1234-5678 日本語@例.jp"
  ]

private def fallbackFixtures : List Fixture :=
  (combinations [0x3fd0000000000000, 0x3fe8000000000000] 5).map
    (fun scores => { note := "rust@example.test 090-1234-5678", scores := scores.toArray }) ++
  ([
    #[0x8000000000000000, 0, 0x8000000000000000, 0x8000000000000000, 0x8000000000000000],
    #[0x8000000000000000, 0, 0x8000000000000000, 0, 0x8000000000000000],
    #[0xbff0000000000000, 0xbfe0000000000000, 0xc000000000000000, 0xfff0000000000000, 0xfff8000000000000],
    #[0x7ff0000000000000, 0x3ff0000000000000, 0x7ff0000000000000, 0xfff0000000000000, 0xfff8000000000000],
    #[0x7ff8000000000002, 0x7ff8000000000001, 0x7ff0000000000003, 0x7ff0000000000000, 0x7ff8000000000002],
    #[0xfff8000000000002, 0xfff8000000000001, 0xfff0000000000003, 0xfff0000000000001, 0xfff8000000000001]
  ] : List (Array UInt64)).map fun scores => { note := "", scores := scores }

private def cases : List (Fixture × Verdict) :=
  let fixtures := axisSignalFixtures ++ (lexicalFixtures ++ maskFixtures).map
    (fun note => { note := note }) ++ fallbackFixtures
  fixtures.flatMap fun fixture => verdicts.map (fixture, ·)

private def signalJson (signal : AxisSignal) : Json :=
  Json.mkObj [
    ("axis_index", toJson signal.axis.index),
    ("axis_name", toJson signal.axis.name),
    ("axis_label_ja", toJson signal.axis.label),
    ("polarity", toJson (polarityName signal.polarity)),
    ("matched_terms", toJson signal.matchedTerms)]

private def noteRow (id : Nat) (fixture : Fixture) (verdict : Verdict) : Json :=
  let analysis := analyzeNote fixture.note verdict
  let application (reason : ReasonCode) :=
    let (axis, resolved) := resolveIntent verdict reason analysis.signals
      (fun axis => fixture.scores[axis.index]!)
    Json.mkObj [
      ("reason", toJson (reasonName reason)),
      ("targeted_axis_index", toJson axis.index),
      ("targeted_axis_name", toJson axis.name),
      ("resolved_reason_code", toJson (reasonName resolved)),
      ("extracted_axes", toJson ((evidenceAxes axis analysis.signals).map Axis.index)),
      ("extracted_tags", toJson (evidenceTags axis analysis))]
  Json.mkObj [
    ("case_id", toJson id),
    ("note", toJson fixture.note),
    ("verdict", toJson (verdictName verdict)),
    ("score_bits", toJson (fixture.scores.map UInt64.toNat)),
    ("analysis", Json.mkObj [
      ("sanitized_note", toJson analysis.sanitizedNote), ("pii_masked", toJson analysis.piiMasked),
      ("signals", toJson (analysis.signals.map signalJson)), ("extracted_tags", toJson analysis.tags)]),
    ("applications", toJson (fixture.reasons.map application))]

def json : Json :=
  Json.mkObj [
    ("schema_version", toJson (1 : Nat)),
    ("case_count", toJson cases.length),
    ("application_count", toJson (cases.foldl (fun total (fixture, _) => total + fixture.reasons.length) 0)),
    ("lexicon", Json.mkObj [
      ("axis_keywords", toJson (axes.map Axis.keywords)),
      ("concern_cues", toJson concernCues), ("positive_cues", toJson positiveCues),
      ("contrast_boundaries", toJson contrastBoundaries),
      ("punctuation_boundaries", toJson punctuationBoundaries)]),
    ("cases", toJson (cases.enum.map (fun (id, fixture, verdict) => noteRow id fixture verdict)))]

def main : IO Unit := IO.println FeedbackNoteOracle.json.compress

end FeedbackNoteOracle
