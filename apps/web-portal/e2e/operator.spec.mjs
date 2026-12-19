import { test, expect } from './fixtures.mjs';

const dispatch = { id: "job-3001", code: "JOB-TYO-3001", keyword: "HorizonDB" };
const placement = { id: "job-3003", code: "JOB-TYO-3003", keyword: "JOB-TYO-3003" };
const operator = "op-a";
const recommendedStaff = "stf-1001";
const eligibleStaff = "stf-1002";
const conflictStaff = "stf-1005-conflict";
const placementStaff = "stf-1-1079"; // Unlike stf-1004, this seeded candidate starts without an introduction.

const jobsPath = "/api/v1/jobs";
const candidatesPath = (job) => `${jobsPath}/${job.id}/candidates`;
const staffPath = (id) => `/api/v1/staff/${id}`;
const introductionsPath = "/api/v1/introductions";
const auditPath = "/api/v1/audit/chain";

const jobList = (page) => page.getByRole("listbox", { name: "求人案件リスト" });
const jobOption = (page, id) => jobList(page).locator(`[data-job-id="${id}"]`);
const jobDetails = (page) => page.locator("#selected-job-detail");
const cards = (page) => page.locator("#proposals-container .proposal-card");
const card = (page, id) => cards(page).and(page.locator(`[data-staff-id="${id}"]`));
const status = (page) => page.getByRole("status");

function waitForApi(page, method, path, query = {}) {
  const origin = new URL(page.url()).origin;
  return page.waitForResponse((response) => {
    const url = new URL(response.url());
    return url.origin === origin && url.pathname === path && response.request().method() === method
      && Object.entries(query).every(([key, value]) => url.searchParams.get(key) === value);
  });
}

async function readApi(response, expectedStatus = 200) {
  expect(response.status(), `${response.request().method()} ${new URL(response.url()).pathname}`).toBe(expectedStatus);
  return response.json();
}

async function expectJobSearch(page, query, ids, action) {
  const [response] = await Promise.all([waitForApi(page, "GET", jobsPath, query), action()]);
  const { jobs } = await readApi(response);
  expect(jobs.map((job) => job.job_id)).toEqual(ids);
  await expect(page.locator("#job-count-badge")).toHaveText(`${ids.length}件`);
  await expect(jobList(page).getByRole("option")).toHaveCount(ids.length);
  for (const id of ids) await expect(jobOption(page, id)).toBeVisible();
}

async function searchByKeyword(page, job) {
  await page.getByRole("textbox", { name: "求人検索キーワード" }).fill(job.keyword);
  await expectJobSearch(page, { q: job.keyword, status: "open" }, [job.id],
    () => page.getByRole("button", { name: /案件を検索/ }).click());
}

async function selectJob(page, job) {
  const [response] = await Promise.all([
    waitForApi(page, "GET", candidatesPath(job), { operator_id: operator, pins: "" }),
    jobOption(page, job.id).click(),
  ]);
  const matching = await readApi(response);
  expect(matching.job.job_id).toBe(job.id);
  await expect(jobOption(page, job.id)).toHaveAttribute("aria-selected", "true");
  await expect(jobDetails(page).getByRole("heading", { name: new RegExp(job.code) })).toBeVisible();
  await expect(status(page)).toContainText(/候補人材マッチング完了/);
  return matching;
}

async function selectCandidate(page, id) {
  const inspect = card(page, id).locator(".btn-inspect-cand");
  const [response] = await Promise.all([
    waitForApi(page, "GET", staffPath(id)),
    inspect.click(),
  ]);
  const { staff } = await readApi(response);
  expect(staff.staff_id).toBe(id);
  await expect(inspect).toHaveAttribute("aria-pressed", "true");
  await expect(page.locator("#selected-candidate-badge")).toContainText(staff.staff_code);
  return staff;
}

function eligibleRank(candidates, id) {
  return candidates.filter((candidate) => candidate.eligible).findIndex((candidate) => candidate.staff_id === id) + 1;
}

test.beforeEach(async ({ page }) => {
  await page.goto('/');
  await expect(page.getByLabel("操作オペレーター選択")).toHaveValue(operator);
  await expect(page.locator("#selected-candidate-badge")).toContainText("STF-");
});

test("searches and filters jobs, then shows dispatch conditions and candidate eligibility", async ({ page }) => {
  const occupation = page.getByLabel("職種カテゴリフィルタ");
  const businessType = page.getByLabel("契約形態フィルタ");
  await searchByKeyword(page, dispatch);

  await expectJobSearch(page, { q: dispatch.keyword, occupation: "ISCO-4110" }, [],
    () => occupation.selectOption("ISCO-4110"));
  await expect(jobList(page)).toContainText("条件に一致する案件がありません");

  await expectJobSearch(page, { q: dispatch.keyword, occupation: "ISCO-2512" }, [dispatch.id],
    () => occupation.selectOption("ISCO-2512"));
  const dispatchQuery = { q: dispatch.keyword, occupation: "ISCO-2512" };
  await expectJobSearch(page, { ...dispatchQuery, business_type: "placement" }, [],
    () => businessType.selectOption("placement"));
  await expectJobSearch(page, { ...dispatchQuery, business_type: "dispatch" }, [dispatch.id],
    () => businessType.selectOption("dispatch"));

  const { candidates } = await selectJob(page, dispatch);
  await expect(jobDetails(page)).toContainText("36協定上限 45h/月 (見込 30h)");
  await expect(jobDetails(page)).toContainText("抵触日残 1095日");
  await expect(card(page, recommendedStaff)).toContainText("推奨候補 #1");
  await expect(card(page, eligibleStaff)).toContainText(/適格候補 #\d+/);
  await expect(card(page, eligibleStaff)).toContainText("マッチング評価根拠");

  expect(candidates.find((row) => row.staff_id === conflictStaff)).toMatchObject({
    eligible: false, recommended: false,
  });
  await page.locator("#candidate-pagination-bar").getByRole("button", { name: /末尾/ }).click();
  await expect(card(page, conflictStaff)).toContainText("法令・資格ブロック理由");
  await expect(card(page, conflictStaff).getByText(/労働者派遣法第40条の2.*3年抵触日上限1,095日/)).toBeVisible();
});

test("shows the full specific-purpose prohibition for a dispatch job", async ({ page }) => {
  await searchByKeyword(page, dispatch);
  await selectJob(page, dispatch);
  await expect(jobDetails(page)).toContainText(/第26条第6項/);
  const notice = jobDetails(page).locator(".dispatch-policy-notice");
  await expect(notice, "The notice must prohibit both client interviews and résumé selection")
    .toContainText(/派遣先による事前面(?:談|接).*履歴書選考.*(?:禁止|できません)/);
  await expect(notice).toBeVisible();
});

test("compares five axes for no more than three candidates after changing the selection", async ({ page }) => {
  await searchByKeyword(page, dispatch);
  await selectJob(page, dispatch);
  const radar = page.getByRole("img", { name: "候補者5軸比較レーダーチャート" });
  const series = radar.locator('polygon:not([fill="none"])');
  const legend = page.locator("#radar-legend .radar-legend-item");
  const radarItem = (id) => legend.and(page.locator(`[data-staff-id="${id}"]`));
  const comparison = radarItem(eligibleStaff);

  await expect(radar).toBeVisible();
  await expect(radar.locator("text")).toHaveText(["スキル", "資格・実績", "通勤利便", "単価適合", "定着予測"]);
  await expect(series).toHaveCount(3);
  await expect(legend).toHaveCount(3);
  await expect(comparison).toHaveCount(0);
  await selectCandidate(page, eligibleStaff);

  await expect(comparison).toHaveAttribute("aria-pressed", "true");
  await expect(series, "Selecting another candidate must not add a fourth radar series").toHaveCount(3);
  await expect(legend).toHaveCount(3);

  const lead = radarItem(recommendedStaff);
  const [detail] = await Promise.all([
    waitForApi(page, "GET", staffPath(recommendedStaff)),
    lead.press("Enter"),
  ]);
  expect((await readApi(detail)).staff.staff_id).toBe(recommendedStaff);
  await expect(lead).toHaveAttribute("aria-pressed", "true");
  await expect(page.locator("#selected-candidate-badge")).toContainText("STF-TYO-1001");
});

test("opens a candidate's public route and employment history, then persists unverified evidence", async ({ page }) => {
  await searchByKeyword(page, dispatch);
  await selectJob(page, dispatch);
  await selectCandidate(page, eligibleStaff);
  await selectCandidate(page, recommendedStaff);

  const map = page.getByRole("img", { name: "公開通勤経路マップ" });
  await expect(map).toBeVisible();
  await expect(map.locator("polyline")).toBeVisible();
  await expect(map).toContainText("西新宿エリア");
  const route = page.locator("#commute-route-summary");
  await expect(route).toContainText(/新宿駅.*四ツ谷・大手町.*東京駅/);
  await expect(route).toContainText(/片道 約\d+分.*自宅番地は非公開/);

  const history = page.locator("#candidate-employment-history");
  await expect(history.getByText("メトロポリタンフィンテック株式会社（派遣就業）", { exact: true })).toBeVisible();
  await expect(history).toContainText("本番障害ゼロ・型安全設計で高評価");
  const evidence = page.locator("#candidate-evidence-list");
  const seededEvidence = evidence.locator(".mini-card").filter({ hasText: "次期Rust案件での再指名希望" });
  await expect(seededEvidence).toContainText("確認済み（デモ例）");

  const note = "E2E: 模擬コード審査の全チェック項目に合格";
  await page.getByLabel("エビデンス種別").selectOption("work_fact");
  await page.getByLabel("情報源").selectOption("authorized_reference");
  await page.getByPlaceholder(/客観的事実メモ/).fill(note);
  const [saved] = await Promise.all([
    waitForApi(page, "POST", `${staffPath(recommendedStaff)}/evidence`),
    page.locator("#add-evidence-form").getByRole("button", { name: /追記/ }).click(),
  ]);
  const { added } = await readApi(saved, 201);
  expect(added).toMatchObject({
    staff_id: recommendedStaff, kind: "work_fact", source: "authorized_reference", verification: "unverified", note,
  });
  const newEvidence = evidence.locator(".mini-card").filter({ hasText: note });
  await expect(newEvidence).toContainText("未確認");
  await expect(page.getByPlaceholder(/客観的事実メモ/)).toHaveValue("");

  await selectCandidate(page, eligibleStaff);
  await expect(newEvidence).toHaveCount(0);
  const reloaded = await selectCandidate(page, recommendedStaff);
  expect(reloaded.evidence_items).toContainEqual(expect.objectContaining({ id: added.id, note, verification: "unverified" }));
  await expect(newEvidence).toContainText("未確認");
  await expect(seededEvidence).toBeVisible();
});

test("records feedback, reranks the pair, and reports whether weights changed", async ({ page }) => {
  await searchByKeyword(page, dispatch);
  const before = await selectJob(page, dispatch);
  const priorRank = eligibleRank(before.candidates, eligibleStaff);
  expect(priorRank).toBeGreaterThan(0);
  await expect(card(page, eligibleStaff)).toContainText(`適格候補 #${priorRank}`);

  const note = "スキル経験は十分だが、自宅駅から東京駅まで乗換負担が大きく希望時給も予算と乖離しているため見送り";
  await card(page, eligibleStaff).getByLabel("自然文フィードバック入力").fill(note);
  const [saved, recalculated] = await Promise.all([
    waitForApi(page, "POST", "/api/v1/matching/feedback"),
    waitForApi(page, "GET", candidatesPath(dispatch), { operator_id: operator, pins: "" }),
    card(page, eligibleStaff).getByRole("button", { name: /見送り/ }).click(),
  ]);
  const { feedback_entry: entry, operator_weights: weights, learning_result: learning } = await readApi(saved);
  const after = await readApi(recalculated);
  expect(entry).toMatchObject({ operator_id: operator, job_id: dispatch.id, staff_id: eligibleStaff, verdict: "REJECT", note });
  expect(entry.extracted_tags.length).toBeGreaterThan(1);
  expect(weights.feedback_count).toBe(before.operator_weights.feedback_count + 1);
  expect(learning.weight_update_blocked_by_score_direction).toBe(true);
  expect(weights.weights_bp).toEqual(before.operator_weights.weights_bp);
  expect(after.operator_weights).toMatchObject({ operator_id: operator, weights_bp: weights.weights_bp });
  const newRank = eligibleRank(after.candidates, eligibleStaff);
  expect(newRank).toBeGreaterThan(priorRank);

  await expect(status(page)).toContainText("フィードバック反映完了");
  await expect(status(page)).toContainText("重みを据え置き");
  await expect(page.locator("#op-retention-badge")).toContainText(`評価 ${weights.feedback_count}件`);
  await expect(page.locator("#weight-bars-container .weight-row-header span:last-child")).toHaveText(
    weights.weights_bp.map((bp) => `${bp} bp (${(bp / 1000).toFixed(2)})`),
  );
  const pager = page.locator("#candidate-pagination-bar");
  await pager.getByLabel("マッチング候補人材表示件数").selectOption("50");
  for (let shown = 50; shown < newRank; shown += 50) {
    await pager.getByRole("button", { name: /次へ/ }).click();
  }
  await expect(card(page, eligibleStaff)).toContainText(`適格候補 #${newRank}`);
  await expect(card(page, eligibleStaff).locator(".feedback-history-strip")).toContainText(note);

  const target = card(page, eligibleStaff);
  await target.getByLabel("評価理由コード").selectOption("SKILL_MISMATCH");
  const [learned] = await Promise.all([
    waitForApi(page, "POST", "/api/v1/matching/feedback"),
    target.getByRole("button", { name: /見送り/ }).click(),
  ]);
  const updated = await readApi(learned);
  expect(updated.learning_result.score_changed_in_verdict_direction).toBe(true);
  expect(updated.operator_weights.weights_bp[0]).toBeLessThan(weights.weights_bp[0]);
  await expect(status(page)).toContainText("重みを更新");
  await expect(page.locator("#op-retention-badge")).toContainText(`評価 ${updated.operator_weights.feedback_count}件`);
});

test("pins an eligible candidate and retains the pin in explicit recalculation", async ({ page }) => {
  await searchByKeyword(page, dispatch);
  const before = await selectJob(page, dispatch);
  expect(before.candidates.find((row) => row.staff_id === eligibleStaff)).toMatchObject({
    eligible: true, pinned: false, recommended: false,
  });
  const [pinned] = await Promise.all([
    waitForApi(page, "GET", candidatesPath(dispatch), { operator_id: operator, pins: eligibleStaff }),
    card(page, eligibleStaff).getByRole("button", { name: /優先ピン留め/ }).click(),
  ]);
  expect((await readApi(pinned)).candidates[0]).toMatchObject({ staff_id: eligibleStaff, pinned: true, recommended: true });
  await expect(status(page)).toContainText("優先ピン留めを設定しました");
  await expect(cards(page).first()).toHaveAttribute("data-staff-id", eligibleStaff);

  const [recalculated] = await Promise.all([
    waitForApi(page, "GET", candidatesPath(dispatch), { operator_id: operator, pins: eligibleStaff }),
    page.getByRole("button", { name: /マッチング再計算/ }).click(),
  ]);
  expect((await readApi(recalculated)).candidates[0]).toMatchObject({ staff_id: eligibleStaff, pinned: true, recommended: true });
  await expect(status(page)).toContainText(/マッチング再計算 #\d+ 完了/);
  await expect(cards(page).first()).toHaveAttribute("data-staff-id", eligibleStaff);
  await expect(card(page, eligibleStaff).getByRole("button", { name: /ピン留め解除/ })).toBeVisible();
});

test("shortlists, records consent and interview, places, then audits the first Class B reveal", async ({ page }) => {
  await searchByKeyword(page, placement);
  await expectJobSearch(page, { q: placement.keyword, business_type: "placement" }, [placement.id],
    () => page.getByLabel("契約形態フィルタ").selectOption("placement"));
  await selectJob(page, placement);
  await expect(jobDetails(page)).toContainText("紹介予定派遣");
  const staff = await selectCandidate(page, placementStaff);

  const note = "E2E: 合成候補者を紹介予定派遣の候補に選定";
  await page.getByPlaceholder(/選定コメント/).fill(note);
  const [created] = await Promise.all([
    waitForApi(page, "POST", introductionsPath),
    page.getByRole("button", { name: "候補選定に登録" }).click(),
  ]);
  const receipt = await readApi(created, 201);
  expect(receipt).toMatchObject({
    created: true,
    introduction: { job_id: placement.id, staff_id: placementStaff, status: "shortlisted", candidate_consent: false, note },
  });
  const introId = receipt.introduction.intro_id;
  const intro = page.locator(`#introductions-list [data-intro-id="${introId}"]`);
  await expect(intro).toContainText(staff.staff_code);
  await expect(intro).toContainText("候補選定済（同意確認待ち）");
  await expect(intro).toContainText(note);

  async function advance(button, action, nextStatus, label, consent) {
    const [response] = await Promise.all([
      waitForApi(page, "POST", `${introductionsPath}/${introId}/action`),
      intro.getByRole("button", { name: button, exact: true }).click(),
    ]);
    expect(response.request().postDataJSON()).toMatchObject({ action });
    const { introduction } = await readApi(response);
    expect(introduction).toMatchObject({
      intro_id: introId, job_id: placement.id, staff_id: placementStaff, status: nextStatus, candidate_consent: consent,
    });
    await expect(intro).toContainText(label);
    return introduction;
  }

  await advance("同意依頼を記録", "request_consent", "requested", "同意依頼を記録済", false);
  await expect(intro.getByRole("button", { name: /事前面談日程を記録|就業決定を記録/ })).toHaveCount(0);
  await advance("本人同意を記録", "record_consent", "consented", "本人同意を記録済", true);
  const interview = await advance("事前面談日程を記録", "propose_interview", "interview_scheduled", "事前面談日程を記録済", true);
  expect(interview.confirmed_slot).toContain("オンライン選考");
  expect(interview.proposed_slots).toContain(interview.confirmed_slot);
  const placed = await advance("就業決定を記録（デモ）", "confirm_placement", "placed", "就業決定を記録済（デモ）", true);
  expect(placed.confirmed_slot).toBe(interview.confirmed_slot);
  await expect(intro.getByRole("button")).toHaveCount(0);

  const piiTab = page.getByRole("tab", { name: /登録スタッフ一覧・個人情報開示履歴/ });
  const audit = page.locator("#audit-integrity-badge");
  const reason = "E2E: 模擬就業決定後の連絡先確認";
  await piiTab.click();
  await expect(audit).toHaveText("Chain Integrity: VERIFIED (0 records)");
  await page.getByLabel(/開示業務理由/).fill(reason);
  await page.getByRole("tab", { name: /求人案件検索 → 案件選択/ }).click();
  const piiPanel = page.locator("#candidate-pii-panel");
  const fixtureEmail = "staff.tyo.1079@example.jp";
  await expect(piiPanel).toContainText("Class B デフォルトマスク");
  await expect(piiPanel).not.toContainText(fixtureEmail);

  const [reveal, auditRead] = await Promise.all([
    waitForApi(page, "POST", `${staffPath(placementStaff)}/reveal-pii`),
    waitForApi(page, "GET", auditPath),
    piiPanel.getByRole("button", { name: /Class B 個別開示監査/ }).click(),
  ]);
  expect(reveal.request().postDataJSON()).toMatchObject({ pii_class: "ClassB", business_reason: reason });
  const result = await readApi(reveal);
  expect(result).toMatchObject({
    decision: "ALLOW", staff_id: placementStaff, pii_class: "ClassB",
    remaining_velocity_budget_15m: 19, unmasked_data: { email: fixtureEmail },
  });
  await expect(piiPanel.locator("#deepdive-pii-audit-msg")).toContainText(/ClassB 開示許可.*残り枠 19件/);
  await expect(piiPanel).toContainText(fixtureEmail);

  const ledger = await readApi(auditRead);
  expect(ledger.verified).toBe(true);
  expect(ledger.records).toHaveLength(1);
  expect(ledger.records[0]).toMatchObject({
    seq: result.audit_seq, target_staff_id: placementStaff, pii_class: "ClassB",
    decision: "Allow", reveal_count_15m: 1, current_hash: result.audit_chain_hash,
  });
  await piiTab.click();
  await expect(audit).toHaveText("Chain Integrity: VERIFIED (1 records)");
  await expect(page.locator("#audit-chain-list")).toContainText(`#${result.audit_seq} [Allow] Role: Operator | Staff: ${placementStaff} | Class: ClassB`);
});
