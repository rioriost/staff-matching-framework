const UNREGISTERED_DEMO_OPERATOR_ID = "demo-default";

const state = {
  demoMode: true,
  tenants: [],
  operators: [],
  currentTenantId: "11111111-1111-1111-1111-111111111111",
  currentOperatorId: UNREGISTERED_DEMO_OPERATOR_ID,
  currentRole: "Operator",
  copilotMode: "query_parse",
  copilotReqSeq: 0,
  jobs: [],
  jobPage: 0,
  jobPageSize: 20,
  selectedJobId: null,
  selectedJob: null,
  jobCandidates: [],
  candidatePage: 0,
  candidatePageSize: 20,
  candidateLimit: 500,
  lastSummary: null,
  globalMcmfSummary: null,
  selectedCandidateStaffId: null,
  pinnedByJob: {},
  feedbackDrafts: {},
  pendingFeedback: new Set(),
  tenantViewSeq: 0,
  operatorViewSeq: 0,
  jobSearchReqSeq: 0,
  candidateReqSeq: 0,
  deepDiveReqSeq: 0,
  evidenceWriteSeq: 0,
  auditReqSeq: 0,
  recalcCount: 0,
};

const AXIS_LABELS = [
  "スキル類似度 (DiskANN)",
  "資格・派遣先実績グラフ (AGE)",
  "通勤利便性 (PostGIS)",
  "単価・マージン適合",
  "6ヶ月定着率予測",
];

const SHORT_AXIS_LABELS = ["スキル", "資格・実績", "通勤利便", "単価適合", "定着予測"];

function setToast(msg) {
  const el = document.getElementById("status-toast");
  if (el) el.textContent = msg;
}

function escapeHtml(raw) {
  return String(raw ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function formatFeedbackVerdictMeta(verdict) {
  switch (String(verdict || "").toUpperCase()) {
    case "ACCEPT":
      return { label: "👍 妥当", bg: "#dcfce7", color: "#166534" };
    case "MODIFY":
      return { label: "✏️ 調整", bg: "#fef3c7", color: "#92400e" };
    case "REJECT":
      return { label: "👎 見送り", bg: "#ffe4e6", color: "#be123c" };
    default:
      return { label: String(verdict || "評価済"), bg: "#e2e8f0", color: "#334155" };
  }
}

function formatReasonCodeJa(code) {
  const map = {
    NATURAL_LANGUAGE_AUTO: "自然文から評価軸を自動解析",
    PRIOR_CLIENT_SUCCESS: "経験・資格・過去実績が合致",
    CULTURE_FIT_HIGH: "職場適性・チーム相性",
    COMMUTE_TOO_FAR: "通勤距離・乗換負担",
    SKILL_MISMATCH: "スキル要件の過不足",
    TARIFF_GAP: "希望時給・単価差",
    RETENTION_RISK: "勤務条件・残業・定着懸念",
  };
  return map[code] || code || "総合評価";
}

function renderFeedbackHistoryStrip(feedbackHistory) {
  if (!Array.isArray(feedbackHistory) || feedbackHistory.length === 0) {
    return "";
  }
  const latest = feedbackHistory[0];
  const meta = formatFeedbackVerdictMeta(latest.verdict);
  const tags = Array.isArray(latest.extracted_tags) ? latest.extracted_tags : [];
  const tagsHtml =
    tags.length > 0
      ? `<div>${tags.map((t) => `<span class="feedback-tag-pill">${escapeHtml(t)}</span>`).join("")}</div>`
      : "";
  const noteHtml = latest.note
    ? `<div style="margin-top:3px;color:#0f172a">💬 「${escapeHtml(latest.note)}」</div>`
    : "";
  const countBadge =
    feedbackHistory.length > 1 ? ` <span style="color:#64748b;font-size:11px">(他${feedbackHistory.length - 1}件の履歴)</span>` : "";

  return `
    <div class="feedback-history-strip">
      <div style="display:flex;justify-content:space-between;align-items:center;gap:6px;flex-wrap:wrap">
        <div>
          <span class="badge" style="background:${meta.bg};color:${meta.color}">${meta.label}</span>
          <strong style="margin-left:4px">${escapeHtml(latest.operator_name || latest.operator_id)}</strong>
          <span style="color:#475569;font-size:11.5px;margin-left:4px">（${escapeHtml(formatReasonCodeJa(latest.reason_code))}）</span>${countBadge}
        </div>
      </div>
      ${noteHtml}
      ${tagsHtml}
    </div>
  `;
}

function operatorJobKey(jobId) {
  return `${state.currentTenantId}::${state.currentOperatorId}::${jobId}`;
}

function renderFeedbackComposerHtml(job, c, isSelected, demoMode) {
  const draftKey = `${operatorJobKey(job.job_id)}::${c.staff_id}`;
  const draft = state.feedbackDrafts[draftKey] || {
    reasonCode: "NATURAL_LANGUAGE_AUTO",
    note: "",
  };
  const sel = (val) => (draft.reasonCode === val ? "selected" : "");
  const disabled = state.pendingFeedback.has(draftKey) ? " disabled" : "";

  const pinLabel = demoMode
    ? c.pinned
      ? "📌 ピン留め解除"
      : "📌 優先ピン留め"
    : c.pinned
    ? "📌 ピン留め解除"
    : "📌 ピン留め";

  const inspectLabel = demoMode
    ? isSelected
      ? "✅ 右ペインに詳細表示中"
      : "🔍 通勤経路・履歴・紹介手続を右ペインに表示"
    : isSelected
    ? "✅ 選択中（右ペイン表示中）"
    : "📋 詳細・通勤経路・紹介手続";

  return `
    <div class="feedback-bar">
      <div class="feedback-card-actions-row">
        <div style="display:flex;gap:6px;flex-wrap:wrap;align-items:center">
          <button type="button" class="btn btn-secondary btn-pin-cand" data-staff="${c.staff_id}">
            ${pinLabel}
          </button>
          <button type="button" class="btn btn-secondary btn-inspect-cand ${isSelected ? "active" : ""}" data-staff="${c.staff_id}">
            ${inspectLabel}
          </button>
        </div>
        <span style="font-size:11.5px;color:${isSelected ? "#1d4ed8" : "#64748b"};font-weight:${isSelected ? "700" : "500"}">
          ${isSelected ? "● 選択中カード" : "カードをクリックして選択"}
        </span>
      </div>

      <div class="feedback-nl-composer">
        <div class="feedback-nl-label-row">
          <span>✍️ オペレーター評価コメント（自然文フィードバック・複数軸学習対応）</span>
          ${
            demoMode
              ? `<span style="font-weight:500;color:#64748b">自由記述から5軸シグナルを抽出し次回採点へ反映</span>`
              : ""
          }
        </div>
        <textarea
          class="feedback-note-input"
          rows="2"
          data-staff="${c.staff_id}"
          aria-label="自然文フィードバック入力"
          placeholder="自然文で妥当性・懸念点・条件交渉メモを入力（例：実務スキルは申し分ないが渋谷まで乗換2回で通勤負荷あり／時給+150円交渉で提案可）"
        >${escapeHtml(draft.note)}</textarea>
        <div class="feedback-submit-row">
          <select class="reason-select" data-staff="${c.staff_id}" aria-label="評価理由コード">
            <option value="NATURAL_LANGUAGE_AUTO" ${sel("NATURAL_LANGUAGE_AUTO")}>🤖 自然文から評価軸を自動解析（自由記述優先）</option>
            <option value="PRIOR_CLIENT_SUCCESS" ${sel("PRIOR_CLIENT_SUCCESS")}>経験・資格・過去実績が合致</option>
            <option value="CULTURE_FIT_HIGH" ${sel("CULTURE_FIT_HIGH")}>職場適性・チーム相性が良好</option>
            <option value="COMMUTE_TOO_FAR" ${sel("COMMUTE_TOO_FAR")}>通勤時間・乗換負担の懸念</option>
            <option value="SKILL_MISMATCH" ${sel("SKILL_MISMATCH")}>スキル要件の過不足</option>
            <option value="TARIFF_GAP" ${sel("TARIFF_GAP")}>希望時給・請求単価の乖離</option>
            <option value="RETENTION_RISK" ${sel("RETENTION_RISK")}>勤務条件・残業・定着懸念</option>
          </select>
          <div class="feedback-verdict-btns">
            <button type="button" class="btn btn-accept fb-btn" data-verdict="ACCEPT" data-staff="${c.staff_id}" data-prop="${c.proposal_id}"${disabled}>${demoMode ? "👍 妥当・採用" : "👍 妥当"}</button>
            <button type="button" class="btn btn-modify fb-btn" data-verdict="MODIFY" data-staff="${c.staff_id}" data-prop="${c.proposal_id}"${disabled}>${demoMode ? "✏️ 条件調整" : "✏️ 調整"}</button>
            <button type="button" class="btn btn-reject fb-btn" data-verdict="REJECT" data-staff="${c.staff_id}" data-prop="${c.proposal_id}"${disabled}>👎 見送り</button>
          </div>
        </div>
      </div>
    </div>
  `;
}

function formatSkillList(skills, fallback = "指定なし") {
  if (!skills) return fallback;
  if (Array.isArray(skills)) {
    return skills.length > 0 ? skills.join(" / ") : fallback;
  }
  if (typeof skills === "object") {
    const entries = Object.entries(skills);
    if (entries.length === 0) return fallback;
    return entries.map(([k, v]) => `${k} (Lv${v})`).join(" / ");
  }
  return String(skills) || fallback;
}

function formatIntroStatusJa(intro) {
  if (!intro) return "進行中";
  if (intro.status_label_ja) return intro.status_label_ja;
  const map = {
    shortlisted: "候補選定済（同意確認待ち）",
    requested: "同意依頼を記録済",
    consented: "本人同意を記録済",
    interview_scheduled: "事前面談日程を記録済",
    placed: "就業決定を記録済（デモ）",
    assigned: "就業決定を記録済（デモ）",
    cancelled: "辞退・見送り",
  };
  return map[intro.status] || intro.status || "進行中";
}

function getRolePiiHeadlineJa(role) {
  const map = {
    Operator:
      "初期表示はイニシャルマスク (山* 太郎)。Class B(実名・電話・住所)は15分20件上限で個別開示可 / Class Aは遮断",
    BranchManager:
      "支店責任者権限により Class B(実名・電話・メール・番地)を開示表示中 / Class A(マイナンバー・口座)は遮断",
    ComplianceOfficer:
      "コンプライアンス統括権限(JIT承認)により Class B(実名・電話・番地)＋Class A(マイナンバー・口座)を完全開示表示中",
    SecurityAdmin:
      "職務分離(SoD)により業務PII復号禁止 — 氏名イニシャルもマスクしKeyVault CMK暗号化鍵ステータスのみ表示",
    FabricAnalyticsReader:
      "INV-FABRIC-06 / INV-PII-02 により全PII・個人識別子・最寄駅を完全遮断し k≥5 統計コホート名に置換",
  };
  return map[role] || map.Operator;
}

function getRolePiiTheme(role) {
  switch (role) {
    case "BranchManager":
      return { bg: "#ecfdf5", border: "#6ee7b7", titleColor: "#065f46", badgeBg: "#059669" };
    case "ComplianceOfficer":
      return { bg: "#f5f3ff", border: "#c4b5fd", titleColor: "#5b21b6", badgeBg: "#7c3aed" };
    case "SecurityAdmin":
      return { bg: "#f8fafc", border: "#94a3b8", titleColor: "#334155", badgeBg: "#475569" };
    case "FabricAnalyticsReader":
      return { bg: "#fff1f2", border: "#fda4af", titleColor: "#9f1239", badgeBg: "#e11d48" };
    default:
      return { bg: "#eff6ff", border: "#93c5fd", titleColor: "#1e40af", badgeBg: "#2563eb" };
  }
}

async function apiFetch(path, options = {}) {
  const headers = Object.assign(
    {
      "Content-Type": "application/json",
      "x-tenant-id": state.currentTenantId,
      "x-operator-id": state.currentOperatorId,
      "x-operator-role": state.currentRole,
      "x-stamp-id": "stamp-jpe-01",
    },
    options.headers || {}
  );
  const res = await fetch(path, Object.assign({}, options, { headers }));
  const data = await res.json();
  return { status: res.status, data };
}

function renderOperatorWeights(op) {
  const container = document.getElementById("weight-bars-container");
  const badge = document.getElementById("op-retention-badge");
  if (!container || !op) return;
  if (badge) {
    badge.textContent = `6ヶ月定着率: ${op.historical_6m_retention_pct.toFixed(1)}% (学習 ${op.feedback_count}回)`;
  }
  container.innerHTML = op.weights_bp
    .map((bp, idx) => {
      const pct = Math.min(100, Math.round((bp / 3000) * 100));
      return `
        <div class="weight-row">
          <div class="weight-row-header">
            <span>${AXIS_LABELS[idx]}</span>
            <span>${bp} bp (${(bp / 1000).toFixed(2)})</span>
          </div>
          <div class="progress-track">
            <div class="progress-fill" style="width: ${pct}%"></div>
          </div>
        </div>
      `;
    })
    .join("");
}

function renderTenantSelect() {
  const tenantSelect = document.getElementById("tenant-select");
  if (!tenantSelect) return;
  tenantSelect.innerHTML = state.tenants
    .map((t) => {
      const label = state.demoMode
        ? `${t.display_name} [${t.isolation_mode}]`
        : t.display_name;
      return `<option value="${escapeHtml(t.tenant_id)}" ${
        t.tenant_id === state.currentTenantId ? "selected" : ""
      }>${escapeHtml(label)}</option>`;
    })
    .join("");
}

function renderOperatorSelect() {
  const opSelect = document.getElementById("operator-select");
  if (!opSelect) return;
  opSelect.disabled = state.operators.length === 0;
  opSelect.innerHTML = state.operators
    .map((o) => {
      const label = state.demoMode
        ? `${o.operator_name} (定着率 ${o.historical_6m_retention_pct.toFixed(1)}%)`
        : o.operator_name;
      return `<option value="${escapeHtml(o.operator_id)}" ${
        o.operator_id === state.currentOperatorId ? "selected" : ""
      }>${escapeHtml(label)}</option>`;
    })
    .join("") || "<option>担当オペレーター未選択</option>";
}

function applyDemoMode(isDemo, notify = true) {
  state.demoMode = Boolean(isDemo);
  document.body.classList.toggle("operator-clean-mode", !state.demoMode);

  const toggleEl = document.getElementById("demo-mode-toggle");
  if (toggleEl) toggleEl.checked = state.demoMode;

  const statusLabel = document.getElementById("demo-mode-status-label");
  if (statusLabel) {
    statusLabel.textContent = state.demoMode
      ? "デモ: ON (解説表示)"
      : "デモ: OFF (実務画面)";
  }

  const centerTitle = document.getElementById("center-section-title");
  if (centerTitle) {
    centerTitle.textContent = state.demoMode
      ? "② 選択案件に対するマッチング人材比較・5軸レーダー"
      : "② マッチング候補人材一覧";
  }

  // If switching to Operator Mode while on Tab 4 (SaaS Admin), return to Tab 1
  if (!state.demoMode) {
    const activeTab = document.querySelector(".tab-btn.active");
    if (activeTab && activeTab.getAttribute("data-tab") === "saas-admin") {
      const firstTab = document.querySelector('.tab-btn[data-tab="matching"]');
      if (firstTab) firstTab.click();
    }
  }

  renderTenantSelect();
  renderOperatorSelect();
  renderJobSidebarList(state.jobs);

  if (state.selectedJob) {
    renderSelectedJobBanner(state.selectedJob);
    if (state.lastSummary) {
      renderCandidatesSummaryBar(
        state.selectedJob,
        state.lastSummary,
        state.globalMcmfSummary
      );
    }
    renderCandidateCards(
      state.selectedJob,
      state.jobCandidates,
      state.globalMcmfSummary
    );
  }

  if (notify) {
    setToast(
      state.demoMode
        ? "🖥️ 表示モード切替: [デモ: ON] — アーキテクチャ解説・5軸レーダー・Lean 4 検証情報を表示します"
        : "💼 表示モード切替: [デモ: OFF (実務モード)] — 説明ノイズを非表示にし、オペレーターが実務で使う情報のみを表示します"
    );
  }
}

async function loadTenantOperators() {
  const { currentTenantId: tenantId, tenantViewSeq } = state;
  const { status, data } = await apiFetch("/api/v1/operators");
  if (tenantViewSeq !== state.tenantViewSeq) return;
  if (status !== 200 || data?.tenant_id !== tenantId || !Array.isArray(data.operators)
      || data.operators.some((operator) => operator?.tenant_id !== tenantId)) {
    const reason = status === 200 ? "対象テナントまたは応答形式が不正" : data?.error || status;
    throw new Error(`テナントのオペレーター一覧を取得できませんでした (${reason})`);
  }
  state.operators = data.operators;
  if (!state.operators.some((operator) => operator.operator_id === state.currentOperatorId)) {
    const operatorId = state.operators[0]?.operator_id ?? UNREGISTERED_DEMO_OPERATOR_ID;
    if (operatorId !== state.currentOperatorId) {
      state.currentOperatorId = operatorId;
      resetOperatorView();
    }
  }
  renderOperatorSelect();
}

async function loadInitialContext() {
  const { tenantViewSeq } = state;
  const [tenantsRes] = await Promise.all([apiFetch("/api/v1/saas/tenants"), loadTenantOperators()]);
  if (tenantViewSeq !== state.tenantViewSeq) return;
  state.tenants = tenantsRes.data.tenants || [];
  renderTenantSelect();
  await refreshAllPanels();
}

async function refreshAllPanels() {
  await Promise.all([
    loadJobsAndCandidates(),
    loadStaffAndAuditChain(),
    loadSaasAdminAndMasterData(),
  ]);
}

function captureOperatorView() {
  // Comparing identities alone would accept a response after switching away and back.
  const seq = state.operatorViewSeq;
  return () => seq === state.operatorViewSeq;
}

function clearCandidateDetail() {
  for (const id of [
    "selected-candidate-badge", "candidate-deepdive-header", "commute-map-svg",
    "commute-route-summary", "candidate-employment-history", "candidate-evidence-list", "introductions-list",
  ]) {
    const element = document.getElementById(id);
    if (element) element.innerHTML = "";
  }
}

function clearMatchingView() {
  state.selectedJob = null;
  state.jobCandidates = [];
  state.lastSummary = null;
  state.globalMcmfSummary = null;
  for (const id of [
    "selected-job-detail", "candidates-summary-bar", "proposals-container",
    "candidate-pagination-bar", "candidate-radar-svg", "radar-legend", "global-mcmf-banner",
    "recalc-status-badge",
  ]) {
    const element = document.getElementById(id);
    if (element) element.innerHTML = "";
  }
  clearCandidateDetail();
}

function resetOperatorView() {
  state.operatorViewSeq += 1;
  clearMatchingView();
  for (const id of [
    "staff-pii-list", "weight-bars-container", "op-retention-badge", "copilot-assist-result",
  ]) {
    const element = document.getElementById(id);
    if (element) element.innerHTML = "";
  }
  for (const id of [
    "evidence-note-input", "intro-note-input", "jit-ticket-input",
    "pii-reason-input",
  ]) {
    const input = document.getElementById(id);
    if (input) input.value = input.defaultValue;
  }
  return captureOperatorView();
}

function selectJobForMatching(jobId) {
  if (jobId !== state.selectedJobId) clearMatchingView();
  state.selectedJobId = jobId;
  state.selectedCandidateStaffId = null;
  state.candidatePage = 0;
}

async function fetchMatchingData(path, isCurrent, label) {
  let res;
  try {
    res = await apiFetch(path);
  } catch (err) {
    if (isCurrent()) throw new Error(`${label} (${err.message || err})`);
    return;
  }
  if (!isCurrent()) return;
  if (res.status !== 200) throw new Error(`${label} (${res.data?.error || res.status})`);
  return res;
}

async function loadJobsAndCandidates(opts = {}) {
  const isCurrentView = captureOperatorView();
  const reqSeq = ++state.jobSearchReqSeq;
  const isCurrent = () => isCurrentView() && reqSeq === state.jobSearchReqSeq;
  const qEl = document.getElementById("job-search-q");
  const btEl = document.getElementById("job-filter-business-type");
  const stEl = document.getElementById("job-filter-status");
  const occEl = document.getElementById("job-filter-occupation");

  const q = qEl ? qEl.value.trim() : "";
  const businessType = btEl ? btEl.value : "all";
  const status = stEl ? stEl.value : "open";
  const occupation = occEl ? occEl.value : "";

  const params = new URLSearchParams({
    tenant_id: state.currentTenantId,
    q,
    business_type: businessType,
    status,
    occupation,
  });

  const jobsRes = await fetchMatchingData(`/api/v1/jobs?${params.toString()}`, isCurrent, "求人一覧を取得できませんでした");
  if (!jobsRes || !isCurrent()) return;
  const jobs = jobsRes.data?.jobs;
  if (!Array.isArray(jobs)) throw new Error("求人一覧の応答形式が不正です");
  state.jobs = jobs;
  if (!opts.keepPage) {
    state.jobPage = 0;
  }

  const countBadge = document.getElementById("job-count-badge");
  if (countBadge) {
    countBadge.textContent = `${jobs.length.toLocaleString()}件`;
  }

  // Ensure a valid job is selected
  if (!state.selectedJobId || !jobs.some((j) => j.job_id === state.selectedJobId)) {
    const firstPermitted = jobs.find((j) => j.is_dispatch_permitted_job) || jobs[0];
    selectJobForMatching(firstPermitted?.job_id ?? null);
  }

  renderJobSidebarList(jobs);

  if (state.selectedJobId) {
    const result = await loadSelectedJobCandidates(state.selectedJobId, { ...opts, isCurrent });
    return isCurrent() ? result : undefined;
  }
  document.getElementById("selected-job-detail").innerHTML =
    `<div style="font-weight:600;color:#475569">検索条件に一致する求人案件がありません。検索条件を変更してください。</div>`;
  document.getElementById("proposals-container").innerHTML =
    `<div class="mini-card">左ペインから求人案件を選択すると、その案件に対するマッチング人材が表示されます。</div>`;
  return "no_job";
}

function renderJobSidebarList(jobs) {
  const jobSidebar = document.getElementById("job-list-sidebar");
  const pagerBar = document.getElementById("job-pagination-bar");
  if (!jobSidebar) return;
  if (jobs.length === 0) {
    if (pagerBar) pagerBar.innerHTML = `<span>該当案件 0件</span>`;
    jobSidebar.innerHTML = `<div class="mini-card">条件に一致する案件がありません。</div>`;
    return;
  }

  const totalPages = Math.max(1, Math.ceil(jobs.length / state.jobPageSize));
  if (state.jobPage >= totalPages) state.jobPage = totalPages - 1;
  if (state.jobPage < 0) state.jobPage = 0;

  const startIdx = state.jobPage * state.jobPageSize;
  const endIdx = Math.min(jobs.length, startIdx + state.jobPageSize);
  const pageJobs = jobs.slice(startIdx, endIdx);

  if (pagerBar) {
    pagerBar.style.cssText =
      "display:flex;flex-direction:column;align-items:stretch;justify-content:flex-start;gap:6px;padding:8px 10px;margin-bottom:8px;background:#f8fafc;border:1px solid #cbd5e1;border-radius:8px;font-size:12px;color:#334155;";
    pagerBar.innerHTML = `
      <div class="job-pagination-row" style="display:flex;align-items:center;justify-content:space-between;gap:6px;width:100%;flex-wrap:nowrap">
        <label style="display:inline-flex;align-items:center;gap:4px;font-weight:600;white-space:nowrap;flex-shrink:0;margin:0">
          <span>表示件数:</span>
          <select id="job-page-size-select" class="page-size-select" style="width:auto;min-width:64px;padding:2px 6px;font-size:11.5px;font-weight:700" aria-label="求人案件表示件数">
            <option value="10" ${state.jobPageSize === 10 ? "selected" : ""}>10件</option>
            <option value="20" ${state.jobPageSize === 20 ? "selected" : ""}>20件</option>
            <option value="50" ${state.jobPageSize === 50 ? "selected" : ""}>50件</option>
          </select>
        </label>
        <span style="white-space:nowrap;font-size:11.5px;flex-shrink:0"><strong>${startIdx + 1}〜${endIdx}件</strong> / 全${jobs.length.toLocaleString()}件</span>
      </div>
      <div class="job-pagination-row job-pagination-row-nav" style="display:flex;align-items:center;justify-content:space-between;gap:4px;width:100%;flex-wrap:nowrap;border-top:1px solid #e2e8f0;padding-top:6px">
        <div class="pager-controls-group" style="display:inline-flex;align-items:center;gap:4px;flex-wrap:nowrap;flex-shrink:0">
          <button type="button" class="btn-pager" id="btn-job-first" title="最初のページ" style="padding:3px 6px;font-size:11px;white-space:nowrap" ${
            state.jobPage <= 0 ? "disabled" : ""
          }>⏮</button>
          <button type="button" class="btn-pager" id="btn-job-prev" style="padding:3px 7px;font-size:11px;white-space:nowrap" ${
            state.jobPage <= 0 ? "disabled" : ""
          }>◀ 前へ</button>
        </div>
        <span class="pager-page-indicator" style="font-weight:700;font-size:11.5px;white-space:nowrap;text-align:center;flex:1">${state.jobPage + 1} / ${totalPages} ページ</span>
        <div class="pager-controls-group" style="display:inline-flex;align-items:center;gap:4px;flex-wrap:nowrap;flex-shrink:0">
          <button type="button" class="btn-pager" id="btn-job-next" style="padding:3px 7px;font-size:11px;white-space:nowrap" ${
            state.jobPage >= totalPages - 1 ? "disabled" : ""
          }>次へ ▶</button>
          <button type="button" class="btn-pager" id="btn-job-last" title="最後のページ" style="padding:3px 6px;font-size:11px;white-space:nowrap" ${
            state.jobPage >= totalPages - 1 ? "disabled" : ""
          }>⏭</button>
        </div>
      </div>
    `;
    const sizeSelect = document.getElementById("job-page-size-select");
    const firstBtn = document.getElementById("btn-job-first");
    const prevBtn = document.getElementById("btn-job-prev");
    const nextBtn = document.getElementById("btn-job-next");
    const lastBtn = document.getElementById("btn-job-last");
    if (sizeSelect) {
      sizeSelect.addEventListener("change", (e) => {
        const nextSize = parseInt(e.target.value, 10);
        if ([10, 20, 50].includes(nextSize)) {
          state.jobPageSize = nextSize;
          state.jobPage = 0;
          renderJobSidebarList(state.jobs);
          setToast(`求人案件一覧の表示件数を ${state.jobPageSize}件/ページ に変更しました`);
        }
      });
    }
    if (firstBtn) {
      firstBtn.addEventListener("click", () => {
        if (state.jobPage > 0) {
          state.jobPage = 0;
          renderJobSidebarList(state.jobs);
        }
      });
    }
    if (prevBtn) {
      prevBtn.addEventListener("click", () => {
        if (state.jobPage > 0) {
          state.jobPage -= 1;
          renderJobSidebarList(state.jobs);
        }
      });
    }
    if (nextBtn) {
      nextBtn.addEventListener("click", () => {
        if (state.jobPage < totalPages - 1) {
          state.jobPage += 1;
          renderJobSidebarList(state.jobs);
        }
      });
    }
    if (lastBtn) {
      lastBtn.addEventListener("click", () => {
        if (state.jobPage < totalPages - 1) {
          state.jobPage = totalPages - 1;
          renderJobSidebarList(state.jobs);
        }
      });
    }
  }

  jobSidebar.innerHTML = pageJobs
    .map((j) => {
      const prohibited = !j.is_dispatch_permitted_job;
      const isSelected = j.job_id === state.selectedJobId;
      const btLabel =
        j.business_type === "placement" ? "紹介予定派遣" : "通常派遣";
      const btColor =
        j.business_type === "placement"
          ? "background:#ede9fe;color:#5b21b6"
          : "background:#dbeafe;color:#1e40af";
      const statusBadge =
        j.status === "closed"
          ? `<span class="badge" style="background:#e2e8f0;color:#475569">募集終了</span>`
          : j.headcount_limit === 0
            ? `<span class="badge" style="background:#e2e8f0;color:#475569">募集枠なし</span>`
            : `<span class="badge" style="background:#dcfce7;color:#166534">募集中 (枠${j.headcount_limit ?? 1}名)</span>`;

      if (!state.demoMode) {
        return `
          <div
            class="job-select-card ${prohibited ? "prohibited" : ""} ${isSelected ? "selected" : ""}"
            role="option"
            aria-selected="${isSelected}"
            data-job-id="${j.job_id}"
          >
            <div style="display:flex;justify-content:space-between;align-items:center;gap:4px;flex-wrap:wrap;margin-bottom:4px">
              <span class="badge" style="${btColor}">${btLabel}</span>
              ${statusBadge}
            </div>
            <strong style="display:block;font-size:13.5px;color:#0f172a">${j.job_code}: ${j.title}</strong>
            <div style="color:#334155;margin-top:2px;font-size:12.5px">🏢 ${j.client_name}（${j.work_station_name}駅）</div>
            <div style="color:#1e3a8a;font-weight:700;font-size:12.5px;margin-top:2px">💴 時給 ¥${j.hourly_pay_yen.toLocaleString()}〜¥${(j.hourly_pay_max_yen || j.hourly_pay_yen + 200).toLocaleString()}</div>
            ${
              prohibited
                ? `<div style="font-size:11.5px;margin-top:3px;font-weight:700;color:#be123c">⛔ 派遣禁止業務（紹介不可）</div>`
                : `<div style="font-size:11.5px;margin-top:3px;color:#475569">${j.isco_label_ja || j.occupation || ""}</div>`
            }
          </div>
        `;
      }

      return `
        <div
          class="job-select-card ${prohibited ? "prohibited" : ""} ${isSelected ? "selected" : ""}"
          role="option"
          aria-selected="${isSelected}"
          data-job-id="${j.job_id}"
        >
          <div style="display:flex;justify-content:space-between;align-items:center;gap:4px;flex-wrap:wrap;margin-bottom:4px">
            <span class="badge" style="${btColor}">${btLabel}</span>
            ${statusBadge}
          </div>
          <strong style="display:block;font-size:13.5px;color:#0f172a">${j.job_code}: ${j.title}</strong>
          <div style="color:#334155;margin-top:2px">🏢 ${j.client_name} (${j.work_station_name}駅)</div>
          <div style="color:#475569">💰 時給 ¥${j.hourly_pay_yen.toLocaleString()} / 請求 ¥${j.client_charge_yen.toLocaleString()}</div>
          <div style="font-size:11.5px;margin-top:4px;font-weight:600;color:${prohibited ? "#be123c" : "#047857"}">
            ${
              prohibited
                ? "⛔ 派遣法第4条禁止業務 (INV-LABOR-03)"
                : `✅ 36協定上限 ${j.max_monthly_overtime_min / 60}h/月 | 職種: ${j.isco_label_ja || j.occupation || j.isco_code}`
            }
          </div>
        </div>
      `;
    })
    .join("");

  jobSidebar.querySelectorAll(".job-select-card").forEach((card) => {
    card.addEventListener("click", async () => {
      const isCurrent = captureOperatorView();
      const jobId = card.getAttribute("data-job-id");
      selectJobForMatching(jobId);
      renderJobSidebarList(state.jobs);
      setToast(`求人案件を選択: ${jobId} — 候補人材マッチングを実行中...`);
      try {
        await loadSelectedJobCandidates(jobId, { isJobSelection: true });
      } catch (err) {
        if (isCurrent() && jobId === state.selectedJobId) setToast(`案件選択エラー: ${err.message || err}`);
      }
    });
  });
}

async function loadSelectedJobCandidates(jobId, opts = {}) {
  const isCurrentView = captureOperatorView();
  const reqSeq = ++state.candidateReqSeq;
  const isCurrent = () => isCurrentView() && reqSeq === state.candidateReqSeq
    && jobId === state.selectedJobId && (!opts.isCurrent || opts.isCurrent());
  const showIneligibleEl = document.getElementById("toggle-show-ineligible");
  const includeIneligible = showIneligibleEl ? showIneligibleEl.checked : true;
  const pinnedList = state.pinnedByJob[operatorJobKey(jobId)] || [];
  const pinsParam = pinnedList.join(",");

  const candRes = await fetchMatchingData(
    `/api/v1/jobs/${encodeURIComponent(jobId)}/candidates?operator_id=${encodeURIComponent(
      state.currentOperatorId
    )}&include_ineligible=${includeIneligible}&limit=${state.candidateLimit}&pins=${encodeURIComponent(
      pinsParam
    )}&_t=${Date.now()}`,
    isCurrent, "候補人材を取得できませんでした"
  );
  if (!candRes || !isCurrent()) return;
  const { job, candidates, summary, operator_weights: weights, solver_elapsed_ms: elapsedMs } = candRes.data ?? {};
  if (job?.job_id !== jobId || !Array.isArray(candidates) || !summary
      || ![summary.total_evaluated, summary.eligible_count, summary.recommended_count, summary.ineligible_count]
        .every((count) => Number.isInteger(count) && count >= 0)) {
    throw new Error("候補人材の応答形式または対象求人が一致しません");
  }
  if (weights) renderOperatorWeights(weights);

  state.selectedJob = job;
  state.jobCandidates = candidates;
  state.lastSummary = summary;
  state.globalMcmfSummary = candRes.data.global_mcmf_summary || null;

  const previousStaffId = state.selectedCandidateStaffId;
  if (
    !state.selectedCandidateStaffId ||
    !candidates.some((c) => c.staff_id === state.selectedCandidateStaffId)
  ) {
    const firstCand = candidates.find((c) => c.eligible) || candidates[0];
    state.selectedCandidateStaffId = firstCand ? firstCand.staff_id : null;
  } else if (opts.afterFeedbackVerdict === "REJECT") {
    const pageStart = state.candidatePage * state.candidatePageSize;
    const pageSlice = candidates.slice(pageStart, pageStart + state.candidatePageSize);
    if (
      pageSlice.length > 0 &&
      !pageSlice.some((c) => c.staff_id === state.selectedCandidateStaffId)
    ) {
      const nextCand = pageSlice.find((c) => c.eligible) || pageSlice[0];
      if (nextCand) {
        state.selectedCandidateStaffId = nextCand.staff_id;
      }
    }
  } else if (
    opts.afterFeedbackVerdict === "ACCEPT" ||
    opts.afterFeedbackVerdict === "MODIFY"
  ) {
    const idx = candidates.findIndex((c) => c.staff_id === state.selectedCandidateStaffId);
    if (idx >= 0) {
      state.candidatePage = Math.floor(idx / state.candidatePageSize);
    }
  }

  if (state.selectedCandidateStaffId !== previousStaffId) clearCandidateDetail();
  renderSelectedJobBanner(job);
  renderCandidatesSummaryBar(job, summary, state.globalMcmfSummary);
  renderCandidateRadarChart(candidates);
  renderCandidateCards(job, candidates, state.globalMcmfSummary);

  state.recalcCount += 1;
  const recalcBadge = document.getElementById("recalc-status-badge");
  const nowStr = new Date().toLocaleTimeString("ja-JP", { hour12: false });
  if (recalcBadge) {
    const timing = Number.isFinite(elapsedMs) && elapsedMs >= 0 ? `デモ BFF 処理 ${elapsedMs} ms` : "処理時間未計測";
    recalcBadge.textContent = `✔ 計算 #${state.recalcCount} (${nowStr} • 表示${candidates.length}名 / ${timing})`;
  }

  let detailNotice = "";
  if (state.selectedCandidateStaffId) {
    try {
      await renderCandidateDeepDive(job, state.selectedCandidateStaffId);
    } catch (err) {
      if (!isCurrent()) return;
      if (!opts.isManualRecalc) throw err;
      clearCandidateDetail();
      detailNotice = "。候補者詳細は取得できませんでした";
    }
  }
  if (!isCurrent()) return;

  if (opts.isManualRecalc || opts.isJobSelection || opts.isRoleChange) {
    ["candidates-summary-bar", "proposals-container", "candidate-deepdive-header"].forEach((id) => {
      const el = document.getElementById(id);
      if (el) {
        el.classList.remove("recalc-flash");
        void el.offsetWidth;
        el.classList.add("recalc-flash");
      }
    });
    if (opts.isManualRecalc) {
      setToast(
        `🔄 [${job.job_code}] マッチング再計算 #${state.recalcCount} 完了 (${nowStr}) — 適格 ${summary.eligible_count}名 / 推奨 ${summary.recommended_count}名 (表示 ${candidates.length}名)${detailNotice}`
      );
    } else if (opts.isJobSelection) {
      setToast(
        `✅ 求人案件 [${job.job_code}: ${job.title}] の候補人材マッチング完了 — 適格 ${summary.eligible_count}名 / 推奨 ${summary.recommended_count}名 (表示 ${candidates.length}名)`
      );
    } else if (opts.isRoleChange) {
      setToast(
        `🔐 RBACロール切替 [${state.currentRole}] 反映完了 — ${getRolePiiHeadlineJa(state.currentRole)}`
      );
    }
  }

  return "computed";
}

function renderSelectedJobBanner(job) {
  const el = document.getElementById("selected-job-detail");
  if (!el || !job) return;
  const btBadge =
    job.business_type === "placement"
      ? `<span class="badge" style="background:#ede9fe;color:#5b21b6">紹介予定派遣${
          state.demoMode ? " (直接雇用移行前提・事前面談可)" : ""
        }</span>`
      : `<span class="badge" style="background:#dbeafe;color:#1e40af">通常派遣${
          state.demoMode ? " (派遣法第26条第6項・事前面談禁止)" : ""
        }</span>`;
  const marginPct =
    job.client_charge_yen > 0
      ? (((job.client_charge_yen - job.hourly_pay_yen) / job.client_charge_yen) * 100).toFixed(1)
      : "0.0";
  const siteAddress =
    job.worksite && job.worksite.address
      ? job.worksite.address
      : `${job.work_station_name}駅周辺`;
  const siteName =
    job.worksite && (job.worksite.site_name || job.worksite.name)
      ? job.worksite.site_name || job.worksite.name
      : job.client_name;
  const conflictDays = job.conflict_date_remaining_days ?? 1095;
  const reqSkillsText = formatSkillList(
    job.required_skills,
    formatSkillList(job.required_qualifications, job.required_skill_summary || "指定なし")
  );
  const prefQualsText = formatSkillList(
    job.preferred_qualifications,
    formatSkillList(job.required_qualifications, "不問")
  );
  const shiftText = job.schedule_text || job.schedule_shift || "09:00-18:00";
  const notesText = job.duties || job.notes || "";

  if (!state.demoMode) {
    el.innerHTML = `
      <div style="display:flex;justify-content:space-between;align-items:flex-start;gap:10px;flex-wrap:wrap">
        <div>
          <div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap;margin-bottom:4px">
            ${btBadge}
            <span class="badge" style="background:#dcfce7;color:#166534">募集枠: ${job.headcount_limit ?? 1}名</span>
            <span class="badge" style="background:#f1f5f9;color:#0f172a">職種: ${job.isco_label_ja || job.occupation || job.isco_code}</span>
          </div>
          <h2 style="font-size:17px;font-weight:800;color:#0f172a">${job.job_code}: ${job.title}</h2>
          <div style="font-size:13px;color:#334155;margin-top:3px">
            <strong>就業先:</strong> ${job.client_name} ／ ${siteName}（📍 ${siteAddress}・最寄: ${job.work_station_name}駅）
          </div>
        </div>
        <div style="text-align:right">
          <div style="font-size:15.5px;font-weight:800;color:#1e3a8a">
            時給 ¥${job.hourly_pay_yen.toLocaleString()}〜¥${(job.hourly_pay_max_yen || job.hourly_pay_yen + 250).toLocaleString()}
          </div>
          <div style="font-size:12px;color:${job.is_dispatch_permitted_job ? "#047857" : "#be123c"};font-weight:600;margin-top:2px">
            ${
              job.is_dispatch_permitted_job
                ? `✔ 残業見込 月${job.expected_monthly_overtime_min / 60}h以内 | 契約期間: ${job.contract_period || "3ヶ月更新"}`
                : "⛔ 派遣禁止業務（紹介不可）"
            }
          </div>
        </div>
      </div>
      <div style="display:flex;gap:14px;flex-wrap:wrap;margin-top:8px;padding-top:8px;border-top:1px dashed #cbd5e1;font-size:12.5px;color:#334155">
        <div><strong>🕒 勤務時間:</strong> ${shiftText}</div>
        <div><strong>🎯 必要スキル:</strong> ${reqSkillsText}</div>
        <div><strong>📜 資格要件:</strong> ${prefQualsText}</div>
        ${notesText ? `<div style="flex:1 1 100%"><strong>💡 業務内容:</strong> ${notesText}</div>` : ""}
      </div>
    `;
    return;
  }

  el.innerHTML = `
    <div style="display:flex;justify-content:space-between;align-items:flex-start;gap:10px;flex-wrap:wrap">
      <div>
        <div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap;margin-bottom:4px">
          <span class="badge badge-lean">選択中の求人案件</span>
          ${btBadge}
          <span class="badge" style="background:#f1f5f9;color:#0f172a">募集枠: ${job.headcount_limit ?? 1}名</span>
          <span class="badge" style="background:#f1f5f9;color:#0f172a">職種: ${job.isco_label_ja || job.occupation || job.isco_code}</span>
        </div>
        <h2 style="font-size:17.5px;font-weight:800;color:#0f172a">${job.job_code}: ${job.title}</h2>
        <div style="font-size:13px;color:#334155;margin-top:3px">
          <strong>派遣先・就業場所:</strong> ${job.client_name} ／ ${siteName}（📍 ${siteAddress}・最寄: ${job.work_station_name}駅）
        </div>
      </div>
      <div style="text-align:right">
        <div style="font-size:15px;font-weight:800;color:#1e3a8a">
          派遣時給 ¥${job.hourly_pay_yen.toLocaleString()} <span style="font-size:12.5px;color:#475569">/ 請求 ¥${job.client_charge_yen.toLocaleString()} (マージン率 ${marginPct}%)</span>
        </div>
        <div style="font-size:12px;color:#047857;font-weight:600;margin-top:2px">
          ${
            job.is_dispatch_permitted_job
              ? `✅ 36協定上限 ${job.max_monthly_overtime_min / 60}h/月 (見込 ${job.expected_monthly_overtime_min / 60}h) | 抵触日残 ${conflictDays}日`
              : "⛔ 労働者派遣法第4条禁止業務（建設・港湾・警備等）— 全候補者の配置をハードブロック"
          }
        </div>
      </div>
    </div>
    <div style="display:flex;gap:14px;flex-wrap:wrap;margin-top:8px;padding-top:8px;border-top:1px dashed #cbd5e1;font-size:12.5px;color:#334155">
      <div><strong>🕒 勤務シフト:</strong> ${shiftText}</div>
      <div><strong>🎯 必須・歓迎スキル:</strong> ${reqSkillsText}</div>
      <div><strong>📜 必須・優遇資格:</strong> ${prefQualsText}</div>
      ${notesText ? `<div style="flex:1 1 100%"><strong>💡 業務内容・備考:</strong> ${notesText}</div>` : ""}
    </div>
  `;
}

function renderCandidatesSummaryBar(job, summary, globalMcmf) {
  const el = document.getElementById("candidates-summary-bar");
  if (!el || !summary) return;
  el.innerHTML = `
    <div class="kpi-box">
      <small>${state.demoMode ? "テナント内評価対象人材" : "候補母集団（登録スタッフ）"}</small>
      <strong>${summary.total_evaluated} 名</strong>
    </div>
    <div class="kpi-box">
      <small>${state.demoMode ? "労務・資格適格人材" : "紹介可能（条件・資格適合）"}</small>
      <strong style="color:#047857">${summary.eligible_count} 名</strong>
    </div>
    <div class="kpi-box">
      <small>${state.demoMode ? `案件推奨枠 (募集枠 ${job?.headcount_limit ?? 1}名 + ピン留め)` : "優先推奨候補"}</small>
      <strong style="color:#1d4ed8">${summary.recommended_count} 名</strong>
    </div>
    <div class="kpi-box">
      <small>${state.demoMode ? "法令・資格ハード除外 (INV-LABOR-03)" : "条件外・法令除外"}</small>
      <strong style="color:#be123c">${summary.ineligible_count} 名</strong>
    </div>
  `;

  const mcmfBanner = document.getElementById("global-mcmf-banner");
  if (mcmfBanner && globalMcmf) {
    const assignmentScope = globalMcmf.optimality_scope === "all_eligible_candidates"
      ? "対象の連結成分で最適割当"
      : "絞り込み候補内で割当（全候補の最適性は未保証）";
    const assignedHere = (globalMcmf.assigned_to_this_job || [])
      .map((a) => `${a.staff_masked_name}(${a.staff_code}: ${(a.final_score * 100).toFixed(1)}点)`)
      .join("、") || "なし";
    const assignedOther = (globalMcmf.assigned_to_other_jobs || [])
      .map((a) => `${a.staff_code} → ${a.job_code}`)
      .join(" / ") || "なし";
    mcmfBanner.innerHTML = `
      <div class="mini-card" style="background:#eff6ff;border-color:#93c5fd;font-size:12px">
        <div style="display:flex;justify-content:space-between;align-items:center;gap:6px;flex-wrap:wrap">
          <strong>🌐 ${assignmentScope} (MCMF)</strong>
          <span class="badge badge-lean">解いた連結成分 ${globalMcmf.solved_components_count}/${globalMcmf.connected_components_count} | 使用エッジ ${globalMcmf.feasible_edges_count}/${globalMcmf.eligible_edges_before_pruning}</span>
        </div>
        <div style="margin-top:4px;color:#1e3a8a">
          <b>当該案件への割当:</b> ${assignedHere} ｜ <b>他案件への割当 (二重ブッキング防止):</b> ${assignedOther}
        </div>
      </div>
    `;
  }
}

function renderCandidateRadarChart(candidates) {
  const svg = document.getElementById("candidate-radar-svg");
  const legend = document.getElementById("radar-legend");
  if (!svg || !legend) return;

  const eligible = candidates.filter((c) => c.eligible);
  const topCompared = eligible.slice(0, 3);
  if (
    state.selectedCandidateStaffId &&
    !topCompared.some((c) => c.staff_id === state.selectedCandidateStaffId)
  ) {
    const sel = candidates.find((c) => c.staff_id === state.selectedCandidateStaffId);
    if (sel) topCompared.push(sel);
  }

  const cx = 150;
  const cy = 128;
  const maxR = 82;
  const colors = ["#2563eb", "#059669", "#d97706", "#9333ea"];

  function polarToXY(angleIdx, ratio) {
    const angle = -Math.PI / 2 + (angleIdx * 2 * Math.PI) / 5;
    return [cx + maxR * ratio * Math.cos(angle), cy + maxR * ratio * Math.sin(angle)];
  }

  const gridLevels = [0.25, 0.5, 0.75, 1.0];
  const gridPolygons = gridLevels
    .map((lvl) => {
      const pts = [0, 1, 2, 3, 4]
        .map((i) => polarToXY(i, lvl).map((v) => v.toFixed(1)).join(","))
        .join(" ");
      return `<polygon points="${pts}" fill="none" stroke="#cbd5e1" stroke-width="1" />`;
    })
    .join("");

  const axesLines = [0, 1, 2, 3, 4]
    .map((i) => {
      const [x, y] = polarToXY(i, 1.0);
      const [lx, ly] = polarToXY(i, 1.24);
      return `
        <line x1="${cx}" y1="${cy}" x2="${x.toFixed(1)}" y2="${y.toFixed(1)}" stroke="#94a3b8" stroke-width="1" />
        <text x="${lx.toFixed(1)}" y="${ly.toFixed(1)}" text-anchor="middle" dominant-baseline="middle" font-size="10.5" font-weight="700" fill="#1e293b">${SHORT_AXIS_LABELS[i]}</text>
      `;
    })
    .join("");

  const candidatePolygons = topCompared
    .map((c, idx) => {
      const color = colors[idx % colors.length];
      const vals = [
        c.breakdown.skill_similarity,
        c.breakdown.graph_credential_fit,
        c.breakdown.commute_ergonomics,
        c.breakdown.tariff_margin_fit,
        c.breakdown.predicted_retention,
      ];
      const pts = vals
        .map((v, i) => polarToXY(i, Math.max(0.08, Math.min(1.0, v))).map((n) => n.toFixed(1)).join(","))
        .join(" ");
      const isFocused = c.staff_id === state.selectedCandidateStaffId;
      return `
        <polygon
          points="${pts}"
          fill="${color}"
          fill-opacity="${isFocused ? "0.26" : "0.10"}"
          stroke="${color}"
          stroke-width="${isFocused ? "2.6" : "1.6"}"
        />
      `;
    })
    .join("");

  svg.innerHTML = `${gridPolygons}${axesLines}${candidatePolygons}`;

  if (topCompared.length === 0) {
    legend.innerHTML = `<div class="mini-card">適格な比較対象候補者がいません（法令ハード制約により全除外）。</div>`;
    return;
  }

  legend.innerHTML = topCompared
    .map((c, idx) => {
      const color = colors[idx % colors.length];
      const isFocused = c.staff_id === state.selectedCandidateStaffId;
      return `
        <div class="radar-legend-item ${isFocused ? "active" : ""}" data-staff-id="${c.staff_id}">
          <div style="display:flex;align-items:center;gap:8px">
            <span style="width:12px;height:12px;border-radius:3px;background:${color};display:inline-block"></span>
            <strong>${c.staff_masked_name}</strong>
            <span style="color:#475569;font-size:11.5px">(${c.home_station_name}駅・片道${c.commute.duration_minutes}分)</span>
          </div>
          <div style="font-weight:700;color:${color}">
            総合 ${(c.final_score * 100).toFixed(1)}点
          </div>
        </div>
      `;
    })
    .join("");

  legend.querySelectorAll(".radar-legend-item").forEach((item) => {
    item.addEventListener("click", async () => {
      const staffId = item.getAttribute("data-staff-id");
      await selectCandidateForDeepDive(staffId);
    });
  });
}

function renderCandidateCards(job, candidates, globalMcmf) {
  const propContainer = document.getElementById("proposals-container");
  const candPagerBar = document.getElementById("candidate-pagination-bar");
  if (!propContainer) return;
  if (candidates.length === 0) {
    if (candPagerBar) candPagerBar.innerHTML = `<span>候補者 0名</span>`;
    propContainer.innerHTML = `<div class="mini-card">この求人案件に対する候補者データがありません。</div>`;
    return;
  }

  const assignedHereSet = new Set(
    ((globalMcmf && globalMcmf.assigned_to_this_job) || []).map((a) => a.staff_id)
  );
  const assignedOtherMap = new Map(
    ((globalMcmf && globalMcmf.assigned_to_other_jobs) || []).map((a) => [a.staff_id, a])
  );

  // Assign global eligible rank before slicing for the current page
  let runningEligibleRank = 0;
  candidates.forEach((c) => {
    if (c.eligible) {
      runningEligibleRank += 1;
      c._eligibleRank = runningEligibleRank;
    } else {
      c._eligibleRank = 0;
    }
  });

  const totalPages = Math.max(1, Math.ceil(candidates.length / state.candidatePageSize));
  if (state.candidatePage >= totalPages) state.candidatePage = totalPages - 1;
  if (state.candidatePage < 0) state.candidatePage = 0;

  const startIdx = state.candidatePage * state.candidatePageSize;
  const endIdx = Math.min(candidates.length, startIdx + state.candidatePageSize);
  const pageCandidates = candidates.slice(startIdx, endIdx);

  const buildCandPagerInner = (suffix = "") => `
    <div class="pager-controls-group" style="display:inline-flex;align-items:center;gap:8px;flex-wrap:wrap">
      <label style="display:inline-flex;align-items:center;gap:6px;font-weight:700;color:#0f172a;white-space:nowrap;margin:0">
        <span>表示件数:</span>
        <select id="candidate-page-size-select${suffix}" class="page-size-select" style="width:auto;min-width:68px;padding:3px 8px;font-size:12px;font-weight:700" aria-label="マッチング候補人材表示件数">
          <option value="10" ${state.candidatePageSize === 10 ? "selected" : ""}>10件</option>
          <option value="20" ${state.candidatePageSize === 20 ? "selected" : ""}>20件</option>
          <option value="50" ${state.candidatePageSize === 50 ? "selected" : ""}>50件</option>
        </select>
      </label>
      <span style="white-space:nowrap">候補人材 <strong>${startIdx + 1}〜${endIdx}名</strong> を表示 / 対象 全<strong>${candidates.length.toLocaleString()}名</strong>（適格 ${runningEligibleRank.toLocaleString()}名）</span>
    </div>
    <div class="pager-controls-group" style="display:inline-flex;align-items:center;gap:6px;flex-wrap:nowrap">
      <button type="button" class="btn-pager" id="btn-cand-first${suffix}" title="最初のページ" style="padding:4px 8px;font-size:11.5px;white-space:nowrap" ${
        state.candidatePage <= 0 ? "disabled" : ""
      }>⏮ 先頭</button>
      <button type="button" class="btn-pager" id="btn-cand-prev${suffix}" style="padding:4px 9px;font-size:11.5px;white-space:nowrap" ${
        state.candidatePage <= 0 ? "disabled" : ""
      }>◀ 前へ</button>
      <span class="pager-page-indicator" style="font-weight:700;white-space:nowrap;padding:0 4px">${state.candidatePage + 1} / ${totalPages} ページ</span>
      <button type="button" class="btn-pager" id="btn-cand-next${suffix}" style="padding:4px 9px;font-size:11.5px;white-space:nowrap" ${
        state.candidatePage >= totalPages - 1 ? "disabled" : ""
      }>次へ ▶</button>
      <button type="button" class="btn-pager" id="btn-cand-last${suffix}" title="最後のページ" style="padding:4px 8px;font-size:11.5px;white-space:nowrap" ${
        state.candidatePage >= totalPages - 1 ? "disabled" : ""
      }>末尾 ⏭</button>
    </div>
  `;

  if (candPagerBar) {
    candPagerBar.innerHTML = buildCandPagerInner("");
  }

  const cardsHtml = pageCandidates
    .map((c) => {
      const eligibleRank = c._eligibleRank;
      const isSelected = c.staff_id === state.selectedCandidateStaffId;
      const statusBadge = !c.eligible
        ? `<span class="badge" style="background:#be123c;color:#ffffff">⛔ ${
            state.demoMode ? "法令・資格ハード制約により配置不可 (INV-LABOR-03)" : "紹介不可（法令・資格条件外）"
          }</span>`
        : c.pinned
        ? `<span class="badge" style="background:#d97706;color:#ffffff">📌 優先ピン留め</span>`
        : c.recommended
        ? `<span class="badge badge-lean">🏆 推奨候補 #${eligibleRank}</span>`
        : `<span class="badge" style="background:#e2e8f0;color:#1e293b">✅ 適格候補 #${eligibleRank}</span>`;

      const mcmfBadge = !state.demoMode
        ? ""
        : assignedHereSet.has(c.staff_id)
        ? `<span class="badge" style="background:#dbeafe;color:#1e40af">🌐 MCMF: 当該案件に割当</span>`
        : assignedOtherMap.has(c.staff_id)
        ? `<span class="badge" style="background:#fef3c7;color:#92400e">🌐 MCMF: 他案件(${assignedOtherMap.get(c.staff_id).job_code})に割当</span>`
        : "";

      const piiTheme = getRolePiiTheme(state.currentRole);
      const ps = c.pii_status || {
        role: state.currentRole,
        class_b_text: `🔒 Class B デフォルトマスク (${c.staff_masked_name})`,
        class_a_text: `⛔ Class A アクセス制限 (${state.currentRole})`,
      };

      if (!state.demoMode) {
        return `
        <article
          class="proposal-card ${isSelected ? "selected-candidate" : ""} ${
            c.pinned ? "pinned-candidate" : ""
          } ${!c.eligible ? "ineligible-candidate" : ""}"
          role="option"
          tabindex="0"
          aria-selected="${isSelected ? "true" : "false"}"
          data-proposal-id="${c.proposal_id}"
          data-staff-id="${c.staff_id}"
        >
          <div class="proposal-top">
            <div>
              <div style="display:flex;gap:6px;align-items:center;flex-wrap:wrap;margin-bottom:4px">
                ${statusBadge}
                <span class="badge" style="background:#f1f5f9;color:#334155">${c.staff_code}</span>
                <span class="badge" style="background:#f1f5f9;color:#0f172a">🚃 ${c.home_station_name}駅 → ${job.work_station_name}駅（片道 ${c.commute.duration_minutes}分）</span>
              </div>
              <div class="proposal-title">${c.staff_masked_name} <span style="font-size:13px;font-weight:600;color:#1e3a8a">（希望時給 ¥${c.desired_hourly_yen.toLocaleString()}）</span></div>
              <div class="proposal-meta">スキル・経験: ${c.skill_summary} ｜ 保有資格: ${formatSkillList(c.qualifications, "なし")}</div>
            </div>
            <div class="score-cluster">
              <span class="score-pill final">${
                c.eligible ? `総合一致度 ${(c.final_score * 100).toFixed(1)}点` : "紹介不可"
              }</span>
            </div>
          </div>

          <div class="candidate-pii-strip" style="background:${piiTheme.bg};border:1px solid ${piiTheme.border};border-radius:8px;padding:6px 10px;margin:6px 0;font-size:12px">
            <div style="font-weight:700;color:${piiTheme.titleColor}">${ps.class_b_text}</div>
          </div>

          <div class="breakdown-grid" style="margin-bottom:8px">
            <div class="bd-item">スキル適合<strong>${(c.breakdown.skill_similarity * 100).toFixed(0)}%</strong></div>
            <div class="bd-item">資格・実績<strong>${(c.breakdown.graph_credential_fit * 100).toFixed(0)}%</strong></div>
            <div class="bd-item">通勤利便性<strong>${(c.breakdown.commute_ergonomics * 100).toFixed(0)}%</strong></div>
            <div class="bd-item">条件・時給<strong>${(c.breakdown.tariff_margin_fit * 100).toFixed(0)}%</strong></div>
            <div class="bd-item">定着実績<strong>${(c.breakdown.predicted_retention * 100).toFixed(0)}%</strong></div>
          </div>

          ${
            !c.eligible
              ? `<div style="margin-bottom:8px;font-size:12px;color:#be123c;font-weight:600">⛔ 除外理由: ${(c.reasons || []).join(" / ")}</div>`
              : ""
          }

          ${renderFeedbackHistoryStrip(c.feedback_history)}
          ${renderFeedbackComposerHtml(job, c, isSelected, false)}
        </article>
        `;
      }

      return `
      <article
        class="proposal-card ${isSelected ? "selected-candidate" : ""} ${
          c.pinned ? "pinned-candidate" : ""
        } ${!c.eligible ? "ineligible-candidate" : ""}"
        role="option"
        tabindex="0"
        aria-selected="${isSelected ? "true" : "false"}"
        data-proposal-id="${c.proposal_id}"
        data-staff-id="${c.staff_id}"
      >
        <div class="proposal-top">
          <div>
            <div style="display:flex;gap:6px;align-items:center;flex-wrap:wrap;margin-bottom:4px">
              ${statusBadge}
              ${mcmfBadge}
              <span class="badge" style="background:${piiTheme.badgeBg};color:#ffffff">🔐 RBAC: ${state.currentRole}</span>
              <span class="badge" style="background:#f1f5f9;color:#334155">${c.staff_code} | ${c.home_area_label || c.home_station_name}</span>
              <span class="badge" style="background:#f1f5f9;color:#0f172a">🚃 ${c.home_station_name}駅 → ${job.work_station_name}駅 (${c.commute.duration_minutes}分 / ${c.commute.distance_km}km)</span>
            </div>
            <div class="proposal-title">${c.staff_masked_name} <span style="font-size:13px;font-weight:500;color:#475569">（希望時給 ¥${c.desired_hourly_yen.toLocaleString()} vs 案件時給 ¥${job.hourly_pay_yen.toLocaleString()}）</span></div>
            <div class="proposal-meta">保有スキル: ${c.skill_summary} | 資格: ${formatSkillList(c.qualifications, "なし")}</div>
          </div>
          <div class="score-cluster">
            <span class="score-pill">初期: ${(c.base_score * 100).toFixed(1)}点</span>
            <span class="score-pill">個人学習後: ${(c.personalized_score * 100).toFixed(1)}点</span>
            <span class="score-pill">Wasm拡張: ${c.plugin_delta >= 0 ? "+" : ""}${(c.plugin_delta * 100).toFixed(1)}点</span>
            <span class="score-pill final">${c.eligible ? `総合採点: ${(c.final_score * 100).toFixed(1)}点` : "配置不可 (0.0点)"}</span>
          </div>
        </div>

        <div class="candidate-pii-strip" style="background:${piiTheme.bg};border:1px solid ${piiTheme.border};border-radius:8px;padding:7px 10px;margin:8px 0;font-size:12px">
          <div style="font-weight:700;color:${piiTheme.titleColor}">${ps.class_b_text}</div>
          <div style="color:#475569;margin-top:2px;font-size:11.5px">${ps.class_a_text}</div>
        </div>

        <div class="breakdown-grid">
          <div class="bd-item">スキル類似度<strong>${(c.breakdown.skill_similarity * 100).toFixed(0)}%</strong></div>
          <div class="bd-item">資格・実績グラフ<strong>${(c.breakdown.graph_credential_fit * 100).toFixed(0)}%</strong></div>
          <div class="bd-item">通勤利便性<strong>${(c.breakdown.commute_ergonomics * 100).toFixed(0)}%</strong></div>
          <div class="bd-item">単価・マージン<strong>${(c.breakdown.tariff_margin_fit * 100).toFixed(0)}%</strong></div>
          <div class="bd-item">6ヶ月定着予測<strong>${(c.breakdown.predicted_retention * 100).toFixed(0)}%</strong></div>
        </div>

        <div style="margin-bottom:10px;font-size:12.5px">
          <strong style="color:${c.eligible ? "#1e3a8a" : "#be123c"}">${c.eligible ? "✔ マッチング評価根拠:" : "⛔ 法令・資格ブロック理由:"}</strong>
          <ul style="margin:4px 0 0 18px;color:#334155">
            ${(c.reasons || []).map((r) => `<li>${r}</li>`).join("")}
          </ul>
        </div>

        <div class="compliance-row">
          <span class="comp-tag" style="${!c.eligible ? "background:#ffe4e6;color:#be123c" : ""}">${c.eligible ? "✅" : "⛔"} ${c.labor_compliance.three_six_status}</span>
          <span class="comp-tag" style="${c.labor_compliance.conflict_date_remaining_days <= 0 ? "background:#ffe4e6;color:#be123c" : ""}">
            ${c.labor_compliance.conflict_date_remaining_days > 0 ? `✅ 抵触日 残${c.labor_compliance.conflict_date_remaining_days}日` : "⛔ 3年抵触日到達 (1095日)"}
          </span>
          <span class="comp-tag">✅ マージン率 ${c.labor_compliance.margin_ratio_pct}%</span>
          ${(c.applied_plugins || []).map((pl) => `<span class="comp-tag">🧩 Wasm: ${pl}</span>`).join("")}
        </div>

        ${renderFeedbackHistoryStrip(c.feedback_history)}
        ${renderFeedbackComposerHtml(job, c, isSelected, true)}
      </article>
    `;
    })
    .join("");

  const bottomPagerHtml = `<div id="candidate-pagination-bottom" class="candidate-pagination-bar">${buildCandPagerInner(
    "-bottom"
  )}</div>`;

  propContainer.innerHTML = cardsHtml + bottomPagerHtml;

  ["", "-bottom"].forEach((suffix) => {
    const sizeSelect = document.getElementById(`candidate-page-size-select${suffix}`);
    const firstBtn = document.getElementById(`btn-cand-first${suffix}`);
    const prevBtn = document.getElementById(`btn-cand-prev${suffix}`);
    const nextBtn = document.getElementById(`btn-cand-next${suffix}`);
    const lastBtn = document.getElementById(`btn-cand-last${suffix}`);
    if (sizeSelect) {
      sizeSelect.addEventListener("change", (e) => {
        const nextSize = parseInt(e.target.value, 10);
        if ([10, 20, 50].includes(nextSize)) {
          state.candidatePageSize = nextSize;
          state.candidatePage = 0;
          renderCandidateCards(job, candidates, globalMcmf);
          setToast(`マッチング候補人材一覧の表示件数を ${state.candidatePageSize}件/ページ に変更しました`);
        }
      });
    }
    if (firstBtn) {
      firstBtn.addEventListener("click", () => {
        if (state.candidatePage > 0) {
          state.candidatePage = 0;
          renderCandidateCards(job, candidates, globalMcmf);
        }
      });
    }
    if (prevBtn) {
      prevBtn.addEventListener("click", () => {
        if (state.candidatePage > 0) {
          state.candidatePage -= 1;
          renderCandidateCards(job, candidates, globalMcmf);
        }
      });
    }
    if (nextBtn) {
      nextBtn.addEventListener("click", () => {
        if (state.candidatePage < totalPages - 1) {
          state.candidatePage += 1;
          renderCandidateCards(job, candidates, globalMcmf);
        }
      });
    }
    if (lastBtn) {
      lastBtn.addEventListener("click", () => {
        if (state.candidatePage < totalPages - 1) {
          state.candidatePage = totalPages - 1;
          renderCandidateCards(job, candidates, globalMcmf);
        }
      });
    }
  });

  // Helper to update card selection highlight in-place without losing input focus
  const syncCardSelectionInPlace = (nextStaffId) => {
    propContainer.querySelectorAll(".proposal-card").forEach((cardEl) => {
      const sid = cardEl.getAttribute("data-staff-id");
      const active = sid === nextStaffId;
      if (active) {
        cardEl.classList.add("selected-candidate");
      } else {
        cardEl.classList.remove("selected-candidate");
      }
      cardEl.setAttribute("aria-selected", active ? "true" : "false");
      const inspectBtn = cardEl.querySelector(".btn-inspect-cand");
      if (inspectBtn) {
        if (active) inspectBtn.classList.add("active");
        else inspectBtn.classList.remove("active");
      }
    });
  };

  propContainer.querySelectorAll(".proposal-card").forEach((card) => {
    card.addEventListener("click", async (ev) => {
      if (
        ev &&
        ev.target &&
        typeof ev.target.closest === "function" &&
        ev.target.closest("button, select, input, textarea, label, a")
      ) {
        return;
      }
      const staffId = card.getAttribute("data-staff-id");
      if (staffId) {
        await selectCandidateForDeepDive(staffId);
      }
    });

    card.addEventListener("keydown", async (ev) => {
      if (ev.target !== card) return;
      if (ev.key === "Enter" || ev.key === " ") {
        if (typeof ev.preventDefault === "function") ev.preventDefault();
        const staffId = card.getAttribute("data-staff-id");
        if (staffId) {
          await selectCandidateForDeepDive(staffId);
        }
      }
    });
  });

  const feedbackContext = operatorJobKey(job.job_id);
  const inSameFeedbackContext = () => feedbackContext === operatorJobKey(state.selectedJobId);
  const isCurrentOperatorView = captureOperatorView();
  const isCurrentFeedbackView = () => isCurrentOperatorView() && inSameFeedbackContext();
  const feedbackDraftKey = (staffId) => `${feedbackContext}::${staffId}`;
  propContainer.querySelectorAll(".feedback-note-input").forEach((textarea) => {
    textarea.addEventListener("input", (ev) => {
      const staffId = ev.currentTarget.getAttribute("data-staff");
      if (!staffId) return;
      const draftKey = feedbackDraftKey(staffId);
      const existing = state.feedbackDrafts[draftKey] || {
        reasonCode: "NATURAL_LANGUAGE_AUTO",
        note: "",
      };
      state.feedbackDrafts[draftKey] = {
        ...existing,
        note: ev.currentTarget.value,
      };
    });
    textarea.addEventListener("focus", async (ev) => {
      const staffId = ev.currentTarget.getAttribute("data-staff");
      if (staffId && state.selectedCandidateStaffId !== staffId) {
        state.selectedCandidateStaffId = staffId;
        syncCardSelectionInPlace(staffId);
        renderCandidateRadarChart(state.jobCandidates);
        await renderCandidateDeepDive(job, staffId);
      }
    });
  });

  propContainer.querySelectorAll(".reason-select").forEach((selEl) => {
    selEl.addEventListener("change", (ev) => {
      const staffId = ev.currentTarget.getAttribute("data-staff");
      if (!staffId) return;
      const draftKey = feedbackDraftKey(staffId);
      const existing = state.feedbackDrafts[draftKey] || {
        reasonCode: "NATURAL_LANGUAGE_AUTO",
        note: "",
      };
      state.feedbackDrafts[draftKey] = {
        ...existing,
        reasonCode: ev.currentTarget.value,
      };
    });
    selEl.addEventListener("focus", async (ev) => {
      const staffId = ev.currentTarget.getAttribute("data-staff");
      if (staffId && state.selectedCandidateStaffId !== staffId) {
        state.selectedCandidateStaffId = staffId;
        syncCardSelectionInPlace(staffId);
        renderCandidateRadarChart(state.jobCandidates);
        await renderCandidateDeepDive(job, staffId);
      }
    });
  });

  propContainer.querySelectorAll(".btn-pin-cand").forEach((btn) => {
    btn.addEventListener("click", async (ev) => {
      if (ev && typeof ev.stopPropagation === "function") ev.stopPropagation();
      const staffId = ev.currentTarget.getAttribute("data-staff");
      await togglePinCandidate(job.job_id, staffId);
    });
  });

  propContainer.querySelectorAll(".btn-inspect-cand").forEach((btn) => {
    btn.addEventListener("click", async (ev) => {
      if (ev && typeof ev.stopPropagation === "function") ev.stopPropagation();
      const staffId = ev.currentTarget.getAttribute("data-staff");
      await selectCandidateForDeepDive(staffId);
    });
  });

  propContainer.querySelectorAll(".fb-btn").forEach((btn) => {
    btn.addEventListener("click", async (ev) => {
      if (ev && typeof ev.stopPropagation === "function") ev.stopPropagation();
      const target = ev.currentTarget;
      const card = target.closest(".proposal-card");
      const reasonSelect = card ? card.querySelector(".reason-select") : null;
      const noteInput = card ? card.querySelector(".feedback-note-input") : null;
      const verdict = target.getAttribute("data-verdict");
      const proposalId = target.getAttribute("data-prop");
      const staffId =
        target.getAttribute("data-staff") ||
        (card ? card.getAttribute("data-staff-id") : null);
      const draftKey = feedbackDraftKey(staffId);
      if (!isCurrentFeedbackView() || state.pendingFeedback.has(draftKey)) return;

      const reasonCode = reasonSelect ? reasonSelect.value : "NATURAL_LANGUAGE_AUTO";
      const noteText = noteInput && typeof noteInput.value === "string" ? noteInput.value.trim() : "";
      const submittedDraft = state.feedbackDrafts[draftKey];
      const currentCard = () => Array.from(propContainer.querySelectorAll(".proposal-card"))
        .find((candidate) => candidate.getAttribute("data-staff-id") === staffId);
      const setVerdictsDisabled = (disabled) => {
        currentCard()?.querySelectorAll(".fb-btn").forEach((button) => {
          button.disabled = disabled;
        });
      };

      state.pendingFeedback.add(draftKey);
      setVerdictsDisabled(true);
      let saved = false;
      try {
        const res = await apiFetch("/api/v1/matching/feedback", {
          method: "POST",
          body: JSON.stringify({
            tenant_id: state.currentTenantId,
            operator_id: state.currentOperatorId,
            proposal_id: proposalId,
            job_id: job.job_id,
            staff_id: staffId,
            verdict,
            reason_code: reasonCode,
            note: noteText,
          }),
        });
        if (res.status < 200 || res.status >= 300) {
          if (isCurrentFeedbackView()) {
            setToast(`⛔ 所見を保存できませんでした (${res.data?.error || res.status})。入力内容は保持しています。`);
          }
          return;
        }
        saved = true;
        // Each edit replaces the draft, even if the user re-enters the same text.
        const draftUnchanged = state.feedbackDrafts[draftKey] === submittedDraft;
        if (draftUnchanged) delete state.feedbackDrafts[draftKey];
        if (draftUnchanged && inSameFeedbackContext()) {
          const renderedCard = currentCard();
          const note = renderedCard?.querySelector(".feedback-note-input");
          const reason = renderedCard?.querySelector(".reason-select");
          if (note) note.value = "";
          if (reason) reason.value = "NATURAL_LANGUAGE_AUTO";
        }
        if (!isCurrentFeedbackView()) return;
        if (staffId) state.selectedCandidateStaffId = staffId;
        if (res.data.operator_weights) {
          renderOperatorWeights(res.data.operator_weights);
        }
        const result = await loadSelectedJobCandidates(job.job_id, {
          afterFeedbackVerdict: verdict,
          isCurrent: isCurrentFeedbackView,
        });
        if (result !== "computed" || !isCurrentFeedbackView()) return;

        const lr = res.data.learning_result || {};
        const tagsSummary = Array.isArray(lr.extracted_tags) && lr.extracted_tags.length > 0
          ? `［抽出シグナル: ${lr.extracted_tags.join(" / ")}］`
          : "";
        setToast(
          `✅ フィードバック反映完了 (${verdict}${noteText ? "・自然文コメント記録済" : ""}): ${tagsSummary || `主軸 ${lr.targeted_axis_name || ""}`} の重みを更新し候補人材を再採点しました`
        );
      } catch {
        if (isCurrentFeedbackView()) {
          setToast(saved
            ? "⚠️ 所見は保存しましたが、再採点結果を表示できませんでした。"
            : "⛔ 所見の保存を確認できませんでした。入力内容は保持しています。");
        }
      } finally {
        state.pendingFeedback.delete(draftKey);
        if (inSameFeedbackContext()) setVerdictsDisabled(false);
      }
    });
  });
}

async function togglePinCandidate(jobId, staffId) {
  const isCurrentView = captureOperatorView();
  const isCurrent = () => isCurrentView() && jobId === state.selectedJobId;
  const key = operatorJobKey(jobId);
  const current = state.pinnedByJob[key] || [];
  const wasPinned = current.includes(staffId);
  state.pinnedByJob[key] = wasPinned ? current.filter((id) => id !== staffId) : [...current, staffId];
  const message = `候補者 ${staffId} の優先ピン留めを${wasPinned ? "解除" : "設定"}しました`;
  try {
    const result = await loadSelectedJobCandidates(jobId);
    if (result === "computed" && isCurrent()) setToast(message);
  } catch (err) {
    if (isCurrent()) setToast(`${message}が、候補一覧を更新できませんでした (${err.message || err})`);
  }
}

async function selectCandidateForDeepDive(staffId) {
  state.selectedCandidateStaffId = staffId;
  const selectedCand = state.jobCandidates.find((c) => c.staff_id === staffId);
  renderCandidateRadarChart(state.jobCandidates);
  if (state.selectedJob) {
    renderCandidateCards(state.selectedJob, state.jobCandidates, state.globalMcmfSummary);
    if (selectedCand) {
      setToast(
        `候補人材を選択: ${selectedCand.staff_masked_name} (${selectedCand.staff_code}) — 右ペインに詳細・通勤経路を表示しました`
      );
    }
    await renderCandidateDeepDive(state.selectedJob, staffId);
  }
}

async function renderCandidateDeepDive(job, staffId) {
  const reqSeq = ++state.deepDiveReqSeq;
  const viewSeq = state.operatorViewSeq;
  const evidenceWriteSeq = state.evidenceWriteSeq;
  const isCurrent = () => reqSeq === state.deepDiveReqSeq && viewSeq === state.operatorViewSeq
    && state.selectedJobId === job.job_id && state.selectedCandidateStaffId === staffId;
  const candEval = state.jobCandidates.find((c) => c.staff_id === staffId);
  const [staffRes, introRes] = await Promise.all([
    apiFetch(`/api/v1/staff/${encodeURIComponent(staffId)}`),
    apiFetch(`/api/v1/introductions?job_id=${encodeURIComponent(job.job_id)}`),
  ]);
  if (!isCurrent()) return;

  const staff = staffRes.data.staff;
  const piiStatus = staffRes.data.pii_status || (candEval && candEval.pii_status) || {
    role: state.currentRole,
    role_policy_ja: getRolePiiHeadlineJa(state.currentRole),
    class_b_text: `🔒 Class B デフォルトマスク (${staff ? staff.masked_display_name : staffId})`,
    class_a_text: `⛔ Class A アクセス制限 (${state.currentRole})`,
  };
  const piiTheme = getRolePiiTheme(state.currentRole);
  const badge = document.getElementById("selected-candidate-badge");
  if (badge && staff) {
    badge.textContent = `${staff.staff_code}: ${staff.masked_display_name}`;
  }

  const headerBox = document.getElementById("candidate-deepdive-header");
  if (headerBox && staff) {
    const iscoText = formatSkillList(staff.isco_codes, staff.occupation || "専門職");
    const availText = staff.availability_text || staff.availability_date || "即日相談可";
    const skillLevelsText = formatSkillList(staff.skill_levels, staff.skill_summary || "なし");
    const qualsText = formatSkillList(staff.qualifications, "なし");
    headerBox.innerHTML = `
      <div style="display:flex;justify-content:space-between;align-items:center;gap:6px;flex-wrap:wrap">
        <strong style="font-size:15px;color:#0f172a">${staff.masked_display_name} (${staff.staff_code})</strong>
        <span class="badge" style="background:#dbeafe;color:#1e40af">${iscoText} | 6ヶ月定着予測 ${(staff.retention_rate_6m * 100).toFixed(0)}%</span>
      </div>
      <div id="candidate-pii-panel" style="background:${piiTheme.bg};border:1px solid ${piiTheme.border};border-radius:8px;padding:8px 10px;margin:8px 0;font-size:12px">
        <div style="display:flex;justify-content:space-between;align-items:center;gap:6px;flex-wrap:wrap;margin-bottom:4px">
          <span class="badge" style="background:${piiTheme.badgeBg};color:#ffffff">🛡️ 現在ロール: ${state.currentRole}</span>
          <span style="font-size:11px;color:#475569;font-weight:600">INV-PII-02 / 15分20件Velocity保護</span>
        </div>
        <div style="font-weight:700;color:${piiTheme.titleColor}">${piiStatus.class_b_text}</div>
        <div style="color:#334155;margin-top:3px">${piiStatus.class_a_text}</div>
        <div style="display:flex;gap:6px;flex-wrap:wrap;margin-top:6px">
          <button type="button" class="btn btn-secondary btn-deepdive-reveal" data-staff="${staff.staff_id}" data-class="ClassB" style="padding:3px 8px;font-size:11.5px">🔓 Class B 個別開示監査を実行</button>
          <button type="button" class="btn btn-secondary btn-deepdive-reveal" data-staff="${staff.staff_id}" data-class="ClassA" style="padding:3px 8px;font-size:11.5px">🔐 Class A 個別開示監査を実行</button>
        </div>
        <div id="deepdive-pii-audit-msg" style="margin-top:4px;font-size:11.5px;font-weight:600"></div>
      </div>
      <div style="margin-top:4px;color:#334155">
        📍 居住エリア: ${staff.home_area_label || staff.prefecture_name} (最寄: ${staff.home_station_name}駅 / 通勤上限 ${staff.max_commute_minutes || 60}分)
      </div>
      <div style="margin-top:2px;color:#334155">
        💴 希望時給: ¥${staff.desired_hourly_yen.toLocaleString()} | 稼働条件: ${availText}
      </div>
      <div style="margin-top:2px;color:#475569;font-size:12px">
        🛠️ スキル習熟度: ${skillLevelsText} | 📜 保有資格: ${qualsText}
      </div>
      ${candEval ? renderFeedbackHistoryStrip(candEval.feedback_history) : ""}
    `;

    headerBox.querySelectorAll(".btn-deepdive-reveal").forEach((btn) => {
      btn.addEventListener("click", () =>
        revealPii(staffId, btn.getAttribute("data-class"), "deepdive-pii-audit-msg", isCurrent)
      );
    });
  }

  // Render Public Commute Route SVG Map
  if (candEval && candEval.commute) {
    renderCommuteMapSvg(candEval.commute);
  }

  // Render Employment History & 5-stage evaluations
  const histContainer = document.getElementById("candidate-employment-history");
  if (histContainer && staff) {
    const history = staff.employment_history || [];
    if (history.length === 0) {
      histContainer.innerHTML = `<div class="mini-card">登録済みの過去派遣就業履歴はありません。</div>`;
    } else {
      histContainer.innerHTML = history
        .map((h) => {
          const company = h.employer || h.company || "派遣先企業";
          const role = h.occupation || h.role || "担当業務";
          const period =
            h.period || `${h.start_date || ""} 〜 ${h.end_date || "現在"}`;
          const duties = h.duties || "";
          const evals = Array.isArray(h.evaluations) ? h.evaluations : [];
          const avgRating =
            evals.length > 0
              ? (
                  evals.reduce((acc, e) => acc + (e.rating || 0), 0) /
                  evals.length
                ).toFixed(1)
              : h.evaluation && h.evaluation.overall
              ? h.evaluation.overall
              : "4.8";
          const evalDetails =
            evals.length > 0
              ? evals
                  .map((e) => `${e.dimension}: ★${e.rating} (${e.comment})`)
                  .join(" ／ ")
              : h.evaluation
              ? `スキル:${h.evaluation.skill} / 勤怠:${h.evaluation.attendance} — ${h.evaluation.comment || ""}`
              : "";
          return `
          <div class="mini-card">
            <div style="display:flex;justify-content:space-between;align-items:center;gap:6px;flex-wrap:wrap">
              <strong>${company}</strong>
              <span class="badge badge-lean">平均評価 ★${avgRating}/5</span>
            </div>
            <div style="font-size:12px;color:#334155;margin-top:2px">職種: ${role} | 期間: ${period}</div>
            ${duties ? `<div style="font-size:12px;color:#0f172a;margin-top:2px">${duties}</div>` : ""}
            <div style="font-size:11.5px;color:#475569;margin-top:3px">
              ${evalDetails}
            </div>
          </div>
        `;
        })
        .join("");
    }
  }

  // A detail read that started before the save may still contain the old list.
  if (staff && evidenceWriteSeq === state.evidenceWriteSeq) {
    renderCandidateEvidence(staff.evidence_items || staff.evidence_records || []);
  }

  // Render Dispatch / Placement Lifecycle Records for this job
  if (introRes.status !== 200 || !Array.isArray(introRes.data?.introductions)) {
    document.getElementById("introductions-list").textContent = "紹介手続の一覧を取得できませんでした";
  } else {
    renderIntroductionsList(job, introRes.data.introductions.filter((i) => i.job_id === job.job_id));
  }
}

function renderCandidateEvidence(records) {
  const container = document.getElementById("candidate-evidence-list");
  if (!container) return;
  container.innerHTML = records.length === 0
    ? `<div class="mini-card">エビデンスメモはまだ登録されていません。</div>`
    : records.map((ev) => {
      const verified = ev.verification === "verified";
      const source = ev.source === "unspecified" ? "未指定" : ev.source ?? "未指定";
      return `
        <div class="mini-card">
          <div style="display:flex;justify-content:space-between;font-size:11.5px;color:#475569">
            <span><strong>[${escapeHtml(ev.kind)}]</strong> 申告出典: ${escapeHtml(source)} / 観察日: ${escapeHtml(ev.observed_on ?? "未指定")}</span>
            <strong style="color:${verified ? "#047857" : "#475569"}">${verified ? "確認済み（デモ例）" : "未確認"}</strong>
          </div>
          <div style="margin-top:3px;font-weight:600;color:#0f172a">${escapeHtml(ev.note)}</div>
        </div>
      `;
    }).join("");
}

function renderCommuteMapSvg(commute) {
  const svg = document.getElementById("commute-map-svg");
  const summaryEl = document.getElementById("commute-route-summary");
  if (!svg || !summaryEl) return;

  const pts = commute.public_points || [];
  if (pts.length < 2) {
    svg.innerHTML = "";
    summaryEl.textContent = commute.summary || "";
    return;
  }

  const lats = pts.map((p) => p[0]);
  const lons = pts.map((p) => p[1]);
  const minLat = Math.min(...lats);
  const maxLat = Math.max(...lats);
  const minLon = Math.min(...lons);
  const maxLon = Math.max(...lons);
  const latSpan = Math.max(0.015, maxLat - minLat);
  const lonSpan = Math.max(0.015, maxLon - minLon);

  const padX = 48;
  const padY = 34;
  const w = 360 - padX * 2;
  const h = 190 - padY * 2;

  const projected = pts.map(([lat, lon], idx) => {
    const x = padX + ((lon - minLon) / lonSpan) * w;
    const y = padY + (1 - (lat - minLat) / latSpan) * h;
    return { x, y, idx };
  });

  const polylinePts = projected.map((p) => `${p.x.toFixed(1)},${p.y.toFixed(1)}`).join(" ");
  const labels = commute.station_path || [];

  const gridLines = [0.25, 0.5, 0.75]
    .map(
      (r) => `
      <line x1="0" y1="${(190 * r).toFixed(0)}" x2="360" y2="${(190 * r).toFixed(0)}" stroke="#1e293b" stroke-width="1" />
      <line x1="${(360 * r).toFixed(0)}" y1="0" x2="${(360 * r).toFixed(0)}" y2="190" stroke="#1e293b" stroke-width="1" />
    `
    )
    .join("");

  const nodesSvg = projected
    .map((p, i) => {
      const isStart = i === 0;
      const isEnd = i === projected.length - 1;
      const color = isStart ? "#38bdf8" : isEnd ? "#34d399" : "#facc15";
      const radius = isStart || isEnd ? 6.5 : 4.5;
      const label =
        isStart
          ? `🏠 ${commute.home_area_label}`
          : isEnd
          ? `🏢 ${commute.site_name}`
          : labels[i] || "乗換駅";
      const textY = p.y > 95 ? p.y - 11 : p.y + 16;
      return `
        <circle cx="${p.x.toFixed(1)}" cy="${p.y.toFixed(1)}" r="${radius}" fill="${color}" stroke="#0f172a" stroke-width="2" />
        <text x="${p.x.toFixed(1)}" y="${textY.toFixed(1)}" text-anchor="middle" font-size="10" font-weight="700" fill="#f8fafc">${label}</text>
      `;
    })
    .join("");

  svg.innerHTML = `
    ${gridLines}
    <polyline points="${polylinePts}" fill="none" stroke="#38bdf8" stroke-width="3" stroke-dasharray="5,3" />
    ${nodesSvg}
  `;

  summaryEl.innerHTML = `
    <div><strong>経路:</strong> ${(commute.station_path || []).join(" → ")}</div>
    <div><strong>所要時間・距離:</strong> 片道 約<b>${commute.duration_minutes}分</b>（直線/路線換算 <b>${commute.distance_km}km</b>） — <span style="color:#34d399">自宅番地は非公開 (INV-PII-02)</span></div>
  `;
}

function renderIntroductionActions(intro) {
  const { status, business_type: businessType, candidate_consent: consent } = intro;
  if (!["shortlisted", "requested", "consented", "interview_scheduled"].includes(status)) return "";
  const actions = [];
  if (status === "shortlisted") actions.push(["request_consent", "同意依頼を記録", "btn-secondary"]);
  if (status === "requested") actions.push(["record_consent", "本人同意を記録", "btn-secondary"]);
  if (businessType === "dispatch") {
    actions.push(["propose_interview", "事前面談の制限を確認", "btn-secondary"]);
  } else if (businessType === "placement" && status === "consented" && consent) {
    actions.push(["propose_interview", "事前面談日程を記録", "btn-secondary"]);
  }
  if ((status === "consented" || status === "interview_scheduled") && consent) {
    actions.push(["confirm_placement", "就業決定を記録（デモ）", "btn-accept"]);
  }
  actions.push(["cancel", "辞退・見送り", "btn-reject"]);
  return actions.map(([action, label, style]) => `
    <button type="button" class="btn ${style} btn-intro-action" data-intro="${escapeHtml(intro.intro_id)}" data-action="${action}">
      ${label}
    </button>
  `).join("");
}

function renderIntroductionsList(job, intros) {
  const container = document.getElementById("introductions-list");
  if (!container) return;
  if (intros.length === 0) {
    container.innerHTML = `<div class="mini-card">この案件にはまだ選定済みの紹介手続レコードがありません。上の「候補選定に登録」を押して開始してください。</div>`;
    return;
  }

  container.innerHTML = intros
    .map((intro) => {
      const statusColor =
        intro.status === "assigned" || intro.status === "placed"
          ? "background:#dcfce7;color:#166534"
          : intro.status === "cancelled"
          ? "background:#ffe4e6;color:#be123c"
          : "background:#dbeafe;color:#1e40af";
      const statusLabel = formatIntroStatusJa(intro);
      return `
        <div class="mini-card" data-intro-id="${escapeHtml(intro.intro_id)}">
          <div style="display:flex;justify-content:space-between;align-items:center;gap:6px;flex-wrap:wrap">
            <strong>${escapeHtml(intro.staff_masked_name)} × ${escapeHtml(intro.job_title)}</strong>
            <span class="badge" style="${statusColor}">${escapeHtml(statusLabel)}</span>
          </div>
          <div style="font-size:12px;color:#475569;margin-top:3px">${escapeHtml(intro.note)}</div>
          <div style="display:flex;gap:6px;flex-wrap:wrap;margin-top:8px">
            ${renderIntroductionActions(intro)}
          </div>
        </div>
      `;
    })
    .join("");

  const isCurrentView = captureOperatorView();
  const isCurrent = () => isCurrentView() && state.selectedJobId === job.job_id;
  container.querySelectorAll(".btn-intro-action").forEach((btn) => {
    btn.addEventListener("click", async (ev) => {
      if (!isCurrent()) return;
      const introId = ev.currentTarget.getAttribute("data-intro");
      const action = ev.currentTarget.getAttribute("data-action");
      const unconfirmed = "⚠️ 紹介ステータスの更新を確認できませんでした。再操作の前に記録を確認してください。";
      let res;
      try {
        res = await apiFetch(`/api/v1/introductions/${encodeURIComponent(introId)}/action`, {
          method: "POST",
          body: JSON.stringify({ action }),
        });
      } catch {
        if (isCurrent()) setToast(unconfirmed);
        return;
      }
      if (!isCurrent()) return;
      if (res.status === 400 && res.data?.error === "PRIOR_INTERVIEW_REQUIRES_PLACEMENT") {
        setToast(`⛔ 事前面談の制限: ${res.data.message}`);
        return;
      }
      if (res.status >= 400 && res.status < 500) {
        setToast(`⛔ 紹介ステータスを変更できませんでした (${res.data?.message || res.data?.error || res.status})`);
        return;
      }
      const updated = res.data?.introduction;
      if (res.status !== 200 || updated?.intro_id !== introId || updated.job_id !== job.job_id
          || typeof updated.status !== "string") {
        setToast(unconfirmed);
        return;
      }
      setToast(`紹介ステータスを更新しました: ${formatIntroStatusJa(updated)}`);
      if (state.selectedJob && state.selectedCandidateStaffId) {
        try {
          await renderCandidateDeepDive(state.selectedJob, state.selectedCandidateStaffId);
        } catch {
          if (isCurrent()) setToast("⚠️ 紹介ステータスは更新しましたが、一覧を再取得できませんでした。");
        }
      }
    });
  });
}

async function loadStaffAndAuditChain() {
  const isCurrent = captureOperatorView();
  const [staffRes] = await Promise.all([
    apiFetch(`/api/v1/staff?tenant_id=${encodeURIComponent(state.currentTenantId)}`),
    loadAuditOnly(),
  ]);
  if (!isCurrent()) return;

  if (staffRes.status !== 200 || !Array.isArray(staffRes.data?.staff)) {
    throw new Error(`スタッフ一覧の取得エラー (${staffRes.data?.error || staffRes.status})`);
  }
  const staffList = staffRes.data.staff;
  const visibleStaff = staffList.slice(0, 50);
  const piiSummaries = staffRes.data.pii_summaries || {};
  const piiTheme = getRolePiiTheme(state.currentRole);
  const staffContainer = document.getElementById("staff-pii-list");
  staffContainer.innerHTML =
    `<div style="font-size:12px;color:#475569;margin-bottom:6px;font-weight:600">テナント登録人材 全 ${staffList.length} 名（先頭 ${visibleStaff.length} 名を表示中）</div>` +
    visibleStaff
      .map((s) => {
      const ps = piiSummaries[s.staff_id] || {
        class_b_text: "🔒 デフォルトマスキング保護中 (INV-PII-02)",
        class_a_text: `⛔ Class A アクセス制限 (${state.currentRole})`,
      };
      return `
      <div class="mini-card" data-staff-id="${s.staff_id}">
        <div style="display:flex;justify-content:space-between;align-items:center;gap:8px;flex-wrap:wrap">
          <div>
            <span class="badge" style="background:${piiTheme.badgeBg};color:#ffffff;margin-right:6px">RBAC: ${state.currentRole}</span>
            <strong>${s.masked_display_name} [${s.home_station_name}駅 / ${s.prefecture_name}]</strong>
          </div>
          <div style="display:flex;gap:6px">
            <button class="btn btn-secondary btn-reveal-pii" data-staff="${s.staff_id}" data-class="ClassB">🔓 Class B 開示 (氏名・電話)</button>
            <button class="btn btn-secondary btn-reveal-pii" data-staff="${s.staff_id}" data-class="ClassA">🔐 Class A 開示 (マイナンバー・口座)</button>
          </div>
        </div>
        <div>スキル: ${s.skill_summary}</div>
        <div>保有資格: ${formatSkillList(s.qualifications, "なし")} | 希望時給: ¥${s.desired_hourly_yen.toLocaleString()}</div>
        <div id="pii-box-${s.staff_id}" style="margin-top:6px;padding:6px 8px;border-radius:6px;background:${piiTheme.bg};border:1px solid ${piiTheme.border};font-weight:600;color:${piiTheme.titleColor}">
          <div>${ps.class_b_text}</div>
          <div style="font-size:11.5px;color:#475569;margin-top:2px">${ps.class_a_text}</div>
        </div>
      </div>
    `;
    })
    .join("");

  staffContainer.querySelectorAll(".btn-reveal-pii").forEach((btn) => {
    const staffId = btn.getAttribute("data-staff");
    btn.addEventListener("click", () =>
      revealPii(staffId, btn.getAttribute("data-class"), `pii-box-${staffId}`, isCurrent)
    );
  });
}

async function revealPii(staffId, piiClass, outputId, isCurrent) {
  if (!isCurrent()) return;
  const output = document.getElementById(outputId);
  if (!output) return;
  const canDisplay = () => isCurrent() && document.getElementById(outputId) === output;
  const display = (message, color, toast = message) => {
    output.style.color = color;
    output.textContent = message;
    setToast(toast);
  };
  const jitTicket = document.getElementById("jit-ticket-input")?.value.trim();
  const reason = document.getElementById("pii-reason-input")?.value.trim();
  const showUnconfirmed = () => display(`⛔ ${piiClass} 開示結果を確認できませんでした`, "#be123c");

  let res;
  try {
    res = await apiFetch(`/api/v1/staff/${encodeURIComponent(staffId)}/reveal-pii`, {
      method: "POST",
      body: JSON.stringify({
        pii_class: piiClass,
        business_reason: reason || "",
        jit_ticket_id: jitTicket || null,
      }),
    });
  } catch {
    if (canDisplay()) showUnconfirmed();
    return;
  }
  if (!canDisplay()) return;
  if (res.status === 200 && res.data?.decision === "ALLOW") {
    display(
      `✅ [${state.currentRole}] ${piiClass} 開示許可 (残り枠 ${res.data.remaining_velocity_budget_15m}件・デモ監査 #${res.data.audit_seq}): ${JSON.stringify(res.data.unmasked_data)}`,
      "#047857",
      `✅ [${state.currentRole}] ${piiClass} 開示成功 — SHA-256 監査ハッシュ記録 #${res.data.audit_seq}`
    );
  } else if (res.status >= 400 && res.status < 500) {
    display(formatPiiDenial(piiClass, res.data), "#be123c");
  } else {
    showUnconfirmed();
  }
  await loadAuditOnly();
}

function formatPiiDenial(piiClass, data) {
  const reason = data?.decision || data?.error || "理由を取得できませんでした";
  const receipt = Number.isInteger(data?.audit_seq) ? `（デモ監査 #${data.audit_seq}）` : "";
  return `⛔ ${piiClass} 開示拒否: ${reason}${receipt}`;
}

async function loadAuditOnly() {
  const reqSeq = ++state.auditReqSeq;
  const tenantId = state.currentTenantId;
  const isCurrent = () => reqSeq === state.auditReqSeq && tenantId === state.currentTenantId;
  let auditRes;
  try {
    auditRes = await apiFetch("/api/v1/audit/chain");
  } catch {
    if (isCurrent()) clearAuditList("監査記録を取得できませんでした");
    return;
  }
  if (!isCurrent()) return;
  if (auditRes.status !== 200 || typeof auditRes.data?.verified !== "boolean" || !Array.isArray(auditRes.data.records)) {
    clearAuditList("監査記録を取得できませんでした");
    return;
  }
  renderAuditList(auditRes.data);
}

function clearAuditList(message) {
  const badge = document.getElementById("audit-integrity-badge");
  if (badge) badge.textContent = message;
  const list = document.getElementById("audit-chain-list");
  if (list) list.innerHTML = "";
}

function renderAuditList(auditData) {
  const records = auditData.records.slice().reverse();
  const badge = document.getElementById("audit-integrity-badge");
  if (badge) {
    badge.textContent = auditData.verified
      ? `Chain Integrity: VERIFIED (${records.length} records)`
      : "Chain Integrity: TAMPER DETECTED";
  }
  const container = document.getElementById("audit-chain-list");
  if (records.length === 0) {
    container.innerHTML = `<div class="mini-card">まだ PII 開示監査イベントはありません。左側の「Class B 開示」または「Class A 開示」ボタンを押して検証してください。</div>`;
    return;
  }
  container.innerHTML = records
    .map(
      (r) => `
      <div class="mini-card">
        <div><strong>#${r.seq} [${r.decision}]</strong> Role: <code>${r.role}</code> | Staff: <code>${r.target_staff_id}</code> | Class: <code>${r.pii_class}</code> (15分回数: ${r.reveal_count_15m})</div>
        <div style="font-size:11.5px;color:#475569;word-break:break-all">
          prev: <code>${r.prev_hash.slice(0, 20)}...</code> → curr: <code>${r.current_hash.slice(0, 28)}...</code>
        </div>
      </div>
    `
    )
    .join("");
}

async function loadFabricIqExample() {
  const out = document.getElementById("fabric-iq-result");
  let res;
  try {
    res = await apiFetch("/api/v1/fabric/nl-analytics", {
      method: "POST",
      body: JSON.stringify({ tenant_id: state.currentTenantId }),
    });
  } catch (err) {
    console.warn("Fabric demo request failed", err);
    out.textContent = "Fabric の分析例を取得できませんでした";
    return;
  }
  const d = res.data;
  if (res.status !== 200 || d?.analysis_source !== "demo_fixture") {
    out.textContent = "Fabric の分析例を取得できませんでした";
    return;
  }
  out.innerHTML = `
    <p>固定のサンプルです。Fabric への接続、DAX の実行、RLS・k-匿名性の検証は行っていません。</p>
    <div style="font-weight:700;color:#1e3a8a;margin-bottom:8px">📊 ${d.headline_conclusion || ""}</div>
    <div style="display:grid;grid-template-columns:1fr 1fr;gap:8px;margin-bottom:10px">
      ${(d.operator_comparison || [])
        .map(
          (op) => `
        <div class="mini-card">
          <strong>${op.operator_name}</strong>
          <div>6ヶ月定着率: <b style="color:#047857;font-size:15px">${op.retention_rate_6m_pct}%</b> (配置 ${op.placements_count}名)</div>
          <div>平均片道通勤: ${op.avg_commute_minutes}分 | 36協定残業消化率: ${op.avg_overtime_utilization_pct}%</div>
          <div style="font-size:12px;color:#475569">${op.weight_profile_summary}</div>
        </div>
      `
        )
        .join("")}
    </div>
    <strong>🔍 要因分解の例:</strong>
    <ul style="margin:6px 0 10px 18px">
      ${(d.root_causes || [])
        .map((rc) => `<li><b>${rc.factor}:</b> ${rc.detail}</li>`)
        .join("")}
    </ul>
    <div class="mini-card" style="background:#ecfdf5;border-color:#6ee7b7">
      <strong>💡 推奨アクションの例:</strong> ${d.recommended_action || ""}
    </div>
    <div style="margin-top:8px;font-size:12px;color:#475569">
      <div>DAX の例（未実行）: <code>${escapeHtml(d.example_dax_query)}</code></div>
    </div>
  `;
}

async function loadCopilotExample() {
  const seq = ++state.copilotReqSeq;
  const isCurrentView = captureOperatorView();
  const isCurrent = () => seq === state.copilotReqSeq && isCurrentView();
  const mode = state.copilotMode;
  const out = document.getElementById("copilot-assist-result");
  const showUnavailable = () => {
    if (isCurrent()) out.innerHTML = "<p>業務支援の例を取得できませんでした</p>";
  };
  out.textContent = "業務支援の例を取得中...";

  let res;
  try {
    res = await apiFetch("/api/v1/copilot/assist", {
      method: "POST",
      body: JSON.stringify({ mode }),
    });
  } catch {
    showUnavailable();
    return;
  }
  if (!isCurrent()) return;
  const d = res.data;
  if (res.status !== 200 || d?.assist_source !== "demo_fixture" || d.mode !== mode
      || d.llm_called !== false || d.pii_scrubbed_before_llm !== null
      || !Array.isArray(d.compliance_considerations)) {
    showUnavailable();
    return;
  }
  out.innerHTML = `
    <p>固定のサンプルです。LLM 呼び出し、PII スクラブ、法令適合性の判定は行っていません。</p>
    <div style="font-weight:700;margin-bottom:6px">${escapeHtml(d.title)}</div>
    <p style="white-space:pre-line;margin-bottom:8px">${escapeHtml(d.reply_markdown)}</p>
    <div class="code-preview">${escapeHtml(JSON.stringify(d.structured_filters, null, 2))}</div>
    <div style="font-size:12px;color:#475569">
      確認事項の例: ${d.compliance_considerations.map(escapeHtml).join(" | ")}
    </div>
  `;
}

async function loadSaasAdminAndMasterData() {
  const [metricsRes, masterRes, tenantsRes, hdbRes, contractsRes] = await Promise.all([
    apiFetch("/api/v1/saas/metrics"),
    apiFetch("/api/v1/master/summary"),
    apiFetch("/api/v1/saas/tenants"),
    apiFetch(`/api/v1/horizondb/architecture?tenant_id=${encodeURIComponent(state.currentTenantId)}`),
    apiFetch(`/api/v1/contracts/overview?tenant_id=${encodeURIComponent(state.currentTenantId)}`),
  ]);

  const m = metricsRes.data;
  const demoSample = m.demo_mcmf_sample;
  document.getElementById("saas-metrics-summary").innerHTML = `
    <div class="kpi-box">
      <small>デモ台帳のテナント数 (RLS / Stamp)</small>
      <strong>${m.active_tenants}社 (${m.shared_pool_rls_tenants} / ${m.dedicated_stamp_tenants})</strong>
    </div>
    <div class="kpi-box">
      <small>合成 MCMF サンプル（起動時 1 回・SLO 対象外）</small>
      <strong>${demoSample ? `${demoSample.elapsed_ms} ms (${demoSample.assigned_pairs}組割当)` : "未計測"}</strong>
    </div>
    <div class="kpi-box">
      <small>HorizonDB DiskANN P95 / 監査検証</small>
      <strong>${m.diskann_recall_p95_ms == null ? "未計測" : `${m.diskann_recall_p95_ms} ms`} / ${m.audit_chain_verified ? "Integrity OK" : "未確認"}</strong>
      <small>デモの開示拒否（起動後累計）: ${m.demo_denied_reveal_requests_since_start ?? "未計測"}</small>
    </div>
  `;

  const tenants = tenantsRes.data?.tenants;
  const tenantTable = document.getElementById("tenants-table-container");
  if (tenantsRes.status === 200 && Array.isArray(tenants)) {
    tenantTable.innerHTML = tenants.map((t) => {
      const status = t.stack_status === "not_provisioned_by_demo" ? "デモ登録のみ・Azure 未操作"
        : t.stack_status === "demo_fixture" ? "初期デモデータ・Azure 未確認" : "Azure 状態未確認";
      return `
        <div class="mini-card">
          <strong>${escapeHtml(t.display_name)} (<code>${escapeHtml(t.tenant_slug)}</code>)</strong> — 分離方式例: <b>${escapeHtml(t.isolation_mode)}</b>
          <div>スタック名の例: <code>${escapeHtml(t.stack_name)}</code> (${status}) | デモの有効Wasm拡張: ${escapeHtml(t.enabled_plugins.join(", "))}</div>
          <div style="font-size:12px;color:#475569">タグ設定例（適用未確認）: SecurityControl=${escapeHtml(t.tags?.SecurityControl ?? "未設定")}, CostControl=${escapeHtml(t.tags?.CostControl ?? "未設定")}</div>
        </div>
      `;
    }).join("");
  } else {
    tenantTable.textContent = "デモ台帳を取得できませんでした";
  }

  const md = masterRes.data;
  document.getElementById("master-data-summary").innerHTML = `
    <div class="mini-card">
      <div>🗾 <b>地理・路線マスタ:</b> 全国 ${md.prefecture_count} 都道府県 (JIS X 0401) + 主要駅 PostGIS 座標 (${md.major_stations.map((s) => s.station_name_ja).join("・")})</div>
      <div>👷 <b>ISCO-08 職種＆派遣禁止業務マスタ:</b> ${md.job_categories.length}職種同梱（港湾・建設・警備の派遣法第4条禁止フラグ内蔵）</div>
      <div>⏱️ <b>労働基準法・36協定プリセット:</b> ${md.three_six_presets.map((p) => p.preset_name_ja).join(" / ")}</div>
      <div>📄 <b>派遣契約・債権債務テンプレート:</b> ${md.contract_templates.map((c) => c.title_ja).join(" / ")}</div>
    </div>
  `;

  const hdb = hdbRes.data;
  const hdbBox = document.getElementById("horizondb-core-status");
  if (hdbBox && hdbRes.status === 200) {
    const configValue = (value) => escapeHtml(value ?? "未設定");
    hdbBox.innerHTML = `
      <div class="mini-card" style="margin-bottom:8px">
        <div><strong>Azure HorizonDB 構成例（Azure リソース未検証）:</strong> <code>${configValue(hdb.resource_type)}/${configValue(hdb.cluster_name)}</code> (Pool: <code>${configValue(hdb.pool_name)}</code> / PG: <code>${configValue(hdb.parameter_group_name)}</code>)</div>
        <div style="font-size:12px;color:#334155;margin-top:2px">
          Primary（設定値）: <code>${configValue(hdb.primary_endpoint)}</code> | Replica（設定値）: <code>${configValue(hdb.readonly_replica_endpoint)}</code>
        </div>
        <div style="font-size:12px;color:#334155;margin-top:2px">
          PostgreSQL 接続プローブ: <b>${configValue(hdb.wire_connection_state)}</b>（デモのデータソースはメモリ内）
        </div>
      </div>
      <div style="font-weight:700;font-size:12.5px;margin-bottom:4px">📦 5論理スキーマの構成例 (006_horizon_5schemas_and_pipelines.sql):</div>
      <div style="display:grid;grid-template-columns:1fr;gap:6px;margin-bottom:8px">
        ${(hdb.logical_schemas || [])
          .map(
            (s) => `
          <div class="mini-card" style="padding:6px 10px">
            <div><strong><code>${s.schema_name}</code></strong> — ${s.purpose_ja}</div>
            <div style="font-size:11.5px;color:#475569">Tables/Views: <code>${s.tables_and_views.join(", ")}</code> | FORCE RLS（設計）: ${s.rls_force_enabled ? "あり" : "なし"}</div>
          </div>
        `
          )
          .join("")}
      </div>
      <div style="font-weight:700;font-size:12.5px;margin-bottom:4px">🛡️ AI Staging &amp; Publication Gate（デモデータ）:</div>
      <div class="mini-card" style="margin-bottom:8px;font-size:12px">
        <div>公開済: <b>${hdb.ai_publication_gate.published_records_count}件</b> / 隔離・保留: <b style="color:#be123c">${hdb.ai_publication_gate.quarantined_or_pending_count}件</b></div>
        ${hdb.ai_publication_gate.staging_records
          .map(
            (r) => `
          <div style="margin-top:3px;color:${r.visible_in_published_view ? "#047857" : "#be123c"}">
            [${r.validation_status}] <code>${r.entity_code}</code> (${r.model_version}) ${
              r.validation_errors.length ? "— " + r.validation_errors.join(" / ") : ""
            }
          </div>
        `
          )
          .join("")}
      </div>
      <div style="font-weight:700;font-size:12.5px;margin-bottom:4px">⏱️ <code>pg_durable</code> ワークフロー状態（デモデータ）:</div>
      <div style="display:grid;grid-template-columns:1fr;gap:6px">
        ${(hdb.durable_workflows || [])
          .map(
            (wf) => `
          <div class="mini-card" style="padding:6px 10px;font-size:12px">
            <div><strong>[${wf.workflow_type}]</strong> ${wf.subject_label}</div>
            <div style="color:#1e3a8a">State: <code>${wf.current_state}</code> | WakeAt: <code>${wf.wake_at}</code></div>
          </div>
        `
          )
          .join("")}
      </div>
    `;
  } else if (hdbBox) {
    hdbBox.textContent = "HorizonDB の構成情報を取得できませんでした";
  }

  const cf = contractsRes.data;
  const cfBox = document.getElementById("contracts-finance-status");
  if (cfBox && contractsRes.status === 200) {
    cfBox.innerHTML = `
      <div class="kpi-grid" style="margin-bottom:8px">
        <div class="kpi-box">
          <small>月間派遣請求額合計 (AR 税込)</small>
          <strong style="color:#1d4ed8">¥${(cf.total_ar_invoiced_yen || 0).toLocaleString()}</strong>
        </div>
        <div class="kpi-box">
          <small>月間派遣スタッフ総支給額 (AP)</small>
          <strong style="color:#0f172a">¥${(cf.total_ap_gross_yen || 0).toLocaleString()}</strong>
        </div>
        <div class="kpi-box">
          <small>粗利マージン額（デモデータ）</small>
          <strong style="color:#047857">¥${(cf.gross_profit_yen || 0).toLocaleString()}</strong>
        </div>
      </div>
      <div style="font-weight:700;font-size:12.5px;margin-bottom:4px">📜 3者間派遣契約 (基本契約・26条個別契約・34条就業条件明示書):</div>
      <div style="display:grid;grid-template-columns:1fr;gap:6px;margin-bottom:8px">
        ${(cf.dispatch_contracts || [])
          .map(
            (c) => `
          <div class="mini-card" style="padding:6px 10px;font-size:12px">
            <div><strong>${c.contract_number}</strong> (${c.client_name} / ${c.workplace_name}) — 状態: <b>${c.contract_status}</b></div>
            <div>請求単価 ¥${c.billing_rate_hourly_yen.toLocaleString()} / 支給時給 ¥${c.wage_hourly_yen.toLocaleString()} (マージン率 ${c.margin_ratio_pct}%) | 期間: ${c.start_date}〜${c.end_date}</div>
            <div>雇用契約: <code>${c.employment_contract_number}</code> | 抵触日通知: ${c.conflict_date_notice_confirmed ? "確認済" : "未確認"}</div>
          </div>
        `
          )
          .join("")}
      </div>
      <div style="font-weight:700;font-size:12.5px;margin-bottom:4px">💴 売掛金請求 (AR) &amp; 給与支給買掛金 (AP) 台帳:</div>
      <div style="display:grid;grid-template-columns:1fr 1fr;gap:6px">
        <div>
          ${(cf.ar_receivables || [])
            .map(
              (ar) => `
            <div class="mini-card" style="padding:6px 8px;font-size:11.5px">
              <div><strong>[AR請求] ${ar.ar_id}</strong> (${ar.billing_month})</div>
              <div>${ar.client_name}: 税込 <b>¥${ar.total_invoiced_yen.toLocaleString()}</b> (${ar.invoice_status})</div>
            </div>
          `
            )
            .join("")}
        </div>
        <div>
          ${(cf.ap_payrolls || [])
            .map(
              (ap) => `
            <div class="mini-card" style="padding:6px 8px;font-size:11.5px">
              <div><strong>[AP給与] ${ap.ap_id}</strong> (${ap.pay_period})</div>
              <div>${ap.staff_masked_name}: 総支給 <b>¥${ap.gross_pay_yen.toLocaleString()}</b> / 差引支給 ¥${ap.net_pay_yen.toLocaleString()} (${ap.payroll_status})</div>
            </div>
          `
            )
            .join("")}
        </div>
      </div>
    `;
  } else if (cfBox) {
    cfBox.textContent = "契約・債権債務のサンプルを取得できませんでした";
  }
}

document.addEventListener("DOMContentLoaded", async () => {
  // Tab switching
  document.querySelectorAll(".tab-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      document.querySelectorAll(".tab-btn").forEach((b) => {
        b.classList.remove("active");
        b.setAttribute("aria-selected", "false");
      });
      document.querySelectorAll(".tab-panel").forEach((p) => p.classList.remove("active"));
      btn.classList.add("active");
      btn.setAttribute("aria-selected", "true");
      const tabId = `tab-${btn.getAttribute("data-tab")}`;
      const panel = document.getElementById(tabId);
      if (panel) panel.classList.add("active");
    });
  });

  const demoToggleEl = document.getElementById("demo-mode-toggle");
  if (demoToggleEl) {
    demoToggleEl.addEventListener("change", (e) => {
      applyDemoMode(e.target.checked, true);
    });
  }

  document.getElementById("tenant-select").addEventListener("change", async (e) => {
    const tenantViewSeq = ++state.tenantViewSeq;
    state.currentTenantId = e.target.value;
    state.currentOperatorId = UNREGISTERED_DEMO_OPERATOR_ID;
    state.operators = [];
    resetOperatorView();
    clearAuditList("監査記録を取得中...");
    state.jobs = [];
    state.selectedJobId = null;
    state.selectedCandidateStaffId = null;
    state.jobPage = 0;
    state.candidatePage = 0;
    state.candidateLimit = 500;
    document.getElementById("job-count-badge").textContent = "0件";
    renderJobSidebarList(state.jobs);
    renderOperatorSelect();
    const isCurrentTenant = () => tenantViewSeq === state.tenantViewSeq;
    let isCurrent = isCurrentTenant;
    setToast(`テナント切替: ${state.currentTenantId} — オペレーター取得中`);
    try {
      await loadTenantOperators();
      if (!isCurrentTenant()) return;
      isCurrent = captureOperatorView();
      const operator = state.operators.length ? state.currentOperatorId : "未選択";
      setToast(`テナント切替: ${state.currentTenantId} (オペレーター: ${operator})`);
      await refreshAllPanels();
    } catch (err) {
      if (isCurrent()) setToast(`テナント切替エラー: ${err.message || err}`);
    }
  });

  document.getElementById("operator-select").addEventListener("change", async (e) => {
    state.currentOperatorId = e.target.value;
    const isCurrent = resetOperatorView();
    setToast(`オペレーター切替: ${state.currentOperatorId}`);
    try {
      await Promise.all([loadJobsAndCandidates(), loadStaffAndAuditChain()]);
    } catch (err) {
      if (isCurrent()) setToast(`オペレーター切替エラー: ${err.message || err}`);
    }
  });

  document.getElementById("role-select").addEventListener("change", async (e) => {
    state.currentRole = e.target.value;
    const isCurrent = resetOperatorView();
    setToast(`🔐 RBACロールを [${state.currentRole}] に切替中 — PII保護ポリシーを再評価しています...`);
    try {
      const [result] = await Promise.all([
        state.selectedJobId
          ? loadSelectedJobCandidates(state.selectedJobId, { isRoleChange: true })
          : loadJobsAndCandidates({ isRoleChange: true }),
        loadStaffAndAuditChain(),
      ]);
      if (!result || !isCurrent()) return;
      const staffPiiList = document.getElementById("staff-pii-list");
      if (staffPiiList) {
        staffPiiList.classList.remove("recalc-flash");
        void staffPiiList.offsetWidth;
        staffPiiList.classList.add("recalc-flash");
      }
      setToast(
        `🔐 RBACロール切替 [${state.currentRole}] 反映完了 — ${getRolePiiHeadlineJa(state.currentRole)}`
      );
    } catch (err) {
      if (isCurrent()) setToast(`RBACロール切替エラー: ${err.message || err}`);
    }
  });

  const searchJobs = async (successMessage) => {
    const isCurrent = captureOperatorView();
    try {
      const result = await loadJobsAndCandidates();
      if (result && isCurrent() && successMessage) setToast(successMessage());
    } catch (err) {
      if (isCurrent()) setToast(`求人案件検索エラー: ${err.message || err}`);
    }
  };
  document.getElementById("btn-search-jobs").addEventListener("click", () =>
    searchJobs(() => `求人案件検索完了: ${state.jobs.length}件ヒット`)
  );

  const resetBtn = document.getElementById("btn-reset-jobs");
  if (resetBtn) {
    resetBtn.addEventListener("click", async () => {
      const qEl = document.getElementById("job-search-q");
      const btEl = document.getElementById("job-filter-business-type");
      const stEl = document.getElementById("job-filter-status");
      const occEl = document.getElementById("job-filter-occupation");
      if (qEl) qEl.value = "";
      if (btEl) btEl.value = "all";
      if (stEl) stEl.value = "open";
      if (occEl) occEl.value = "";
      await searchJobs(() => "検索条件を初期状態にリセットしました");
    });
  }

  document.getElementById("job-search-q").addEventListener("keydown", (e) => {
    if (e.key === "Enter") {
      e.preventDefault();
      searchJobs();
    }
  });

  ["job-filter-business-type", "job-filter-status", "job-filter-occupation"].forEach((id) => {
    const el = document.getElementById(id);
    if (el) {
      el.addEventListener("change", () => searchJobs());
    }
  });

  const toggleIneligible = document.getElementById("toggle-show-ineligible");
  if (toggleIneligible) {
    toggleIneligible.addEventListener("change", async () => {
      const jobId = state.selectedJobId;
      if (!jobId) return;
      const isCurrent = captureOperatorView();
      try {
        await loadSelectedJobCandidates(jobId);
      } catch (err) {
        if (isCurrent() && jobId === state.selectedJobId) setToast(`候補人材の表示更新エラー: ${err.message || err}`);
      }
    });
  }

  const pendingEvidence = new Set();
  document.getElementById("add-evidence-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const { selectedCandidateStaffId: staffId, selectedJobId: jobId } = state;
    if (!staffId || !jobId || state.selectedJob?.job_id !== jobId) {
      setToast("エビデンスメモを追記する候補者を選択してください");
      return;
    }
    const isCurrentView = captureOperatorView();
    const isCurrent = () => isCurrentView()
      && state.selectedJobId === jobId && state.selectedCandidateStaffId === staffId;
    const kindEl = document.getElementById("evidence-kind-select");
    const sourceEl = document.getElementById("evidence-source-select");
    const noteEl = document.getElementById("evidence-note-input");
    const { value: kind } = kindEl;
    const { value: source } = sourceEl;
    const originalNote = noteEl.value;
    const note = originalNote.trim();
    if (!note) {
      setToast("エビデンスメモを入力してください");
      return;
    }

    const key = `${state.currentTenantId}::${staffId}`;
    setToast(`候補者 ${staffId} のエビデンスメモを保存中...`);
    if (pendingEvidence.has(key)) return;
    pendingEvidence.add(key);

    const unconfirmed = "⚠️ エビデンスメモの保存を確認できませんでした。入力内容は保持しています。再送する前に記録を確認してください。";
    let response;
    try {
      response = await apiFetch(`/api/v1/staff/${encodeURIComponent(staffId)}/evidence`, {
        method: "POST",
        body: JSON.stringify({ kind, source, note }),
      });
    } catch {
      if (isCurrent()) setToast(unconfirmed);
      return;
    } finally {
      pendingEvidence.delete(key);
    }
    if (!isCurrent()) return;

    const { status, data } = response;
    if (status >= 400 && status < 500) {
      setToast(`⛔ エビデンスメモを保存できませんでした (${data?.error || status})。入力内容は保持しています。`);
      return;
    }
    const added = data?.added;
    if (status !== 201 || data?.staff_id !== staffId || !added?.id || added.verification !== "unverified"
        || !Array.isArray(data.evidence_items)
        || !data.evidence_items.some((item) => item?.id === added.id && item.verification === "unverified")) {
      setToast(unconfirmed);
      return;
    }

    state.evidenceWriteSeq += 1;
    renderCandidateEvidence(data.evidence_items);
    if (noteEl.value === originalNote && kindEl.value === kind && sourceEl.value === source) noteEl.value = "";
    setToast(`候補者 ${staffId} にエビデンスメモを未確認として追記しました`);
  });

  document.getElementById("btn-create-intro").addEventListener("click", async () => {
    const { selectedJob: job, selectedCandidateStaffId: staffId } = state;
    if (!job || !staffId || job.job_id !== state.selectedJobId) {
      setToast("候補選定に登録する案件と候補者を選択してください");
      return;
    }
    const isCurrentView = captureOperatorView();
    const isCurrent = () => isCurrentView()
      && state.selectedJobId === job.job_id && state.selectedCandidateStaffId === staffId;
    const noteEl = document.getElementById("intro-note-input");
    const originalNote = noteEl.value;
    const unconfirmed = "⚠️ 候補選定の登録を確認できませんでした。再送する前に記録を確認してください。";

    let res;
    try {
      res = await apiFetch("/api/v1/introductions", {
        method: "POST",
        body: JSON.stringify({
          job_id: job.job_id,
          staff_id: staffId,
          note: originalNote.trim() || "オペレーターが案件別マッチング画面より候補選定",
        }),
      });
    } catch {
      if (isCurrent()) setToast(unconfirmed);
      return;
    }
    if (!isCurrent()) return;
    if (res.status >= 400 && res.status < 500) {
      setToast(`⛔ 候補選定に登録できませんでした (${res.data?.message || res.data?.error || res.status})`);
      return;
    }
    const introduction = res.data?.introduction;
    const created = res.status === 201 && res.data?.created === true;
    const existing = res.status === 200 && res.data?.created === false;
    if ((!created && !existing) || introduction?.job_id !== job.job_id || introduction.staff_id !== staffId) {
      setToast(unconfirmed);
      return;
    }

    const message = created
      ? `案件 ${job.job_code} × 人材 ${staffId} を候補選定に登録しました`
      : `既存の紹介記録があります (${formatIntroStatusJa(introduction)})。入力したコメントは保存していません。`;
    if (created && noteEl.value === originalNote) noteEl.value = "";
    setToast(message);
    try {
      await renderCandidateDeepDive(job, staffId);
    } catch {
      if (isCurrent()) setToast(`${message} 一覧を再取得できませんでした。`);
    }
  });

  document
    .getElementById("btn-refresh-proposals")
    .addEventListener("click", async (ev) => {
      const isCurrent = captureOperatorView();
      const btn = ev.currentTarget;
      if (btn.disabled) return;
      const originalText = btn.textContent;
      btn.disabled = true;
      btn.textContent = "⏳ 再計算中...";
      let completed = false;
      try {
        const result = state.selectedJobId
          ? await loadSelectedJobCandidates(state.selectedJobId, { isManualRecalc: true })
          : await loadJobsAndCandidates({ isManualRecalc: true });
        if (!isCurrent()) return;
        if (result === "no_job") {
          setToast("再計算の対象となる求人がありません");
          return;
        }
        if (result !== "computed") return;
        completed = true;
        btn.textContent = "✔ 再計算完了";
        setTimeout(() => {
          btn.textContent = originalText;
          btn.disabled = false;
        }, 550);
      } catch (err) {
        if (isCurrent()) setToast(`マッチング再計算エラー: ${err.message || err}`);
      } finally {
        if (!completed) {
          btn.textContent = originalText;
          btn.disabled = false;
        }
      }
    });

  document
    .getElementById("btn-run-fabric-iq")
    .addEventListener("click", () => loadFabricIqExample());

  document.querySelectorAll(".copilot-mode-bar .copilot-mode-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      document
        .querySelectorAll(".copilot-mode-bar .copilot-mode-btn")
        .forEach((b) => b.classList.remove("active"));
      btn.classList.add("active");
      state.copilotMode = btn.getAttribute("data-mode");
      return loadCopilotExample();
    });
  });

  document
    .getElementById("btn-run-copilot")
    .addEventListener("click", () => loadCopilotExample());

  document.getElementById("create-tenant-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const slug = document.getElementById("new-tenant-slug").value.trim();
    const name = document.getElementById("new-tenant-name").value.trim();
    const mode = document.getElementById("new-tenant-mode").value;
    const output = document.getElementById("tenant-stack-output");
    output.textContent = "";
    if (!slug || !name) {
      setToast("デモ台帳に登録するテナントの識別名と表示名を入力してください");
      return;
    }
    const isCurrent = captureOperatorView();
    const unconfirmed = "⚠️ デモ台帳への登録を確認できませんでした。再送する前に一覧を確認してください。";
    let res;
    try {
      res = await apiFetch("/api/v1/saas/tenants", {
        method: "POST",
        body: JSON.stringify({
          tenant_slug: slug,
          display_name: name,
          isolation_mode: mode,
          tier: mode === "DeploymentStamp" ? "DedicatedStamp" : "Enterprise",
          enabled_plugins: ["it-cloud-cert-accelerator"],
        }),
      });
    } catch {
      if (isCurrent()) setToast(unconfirmed);
      return;
    }
    if (!isCurrent()) return;
    if (res.status >= 400 && res.status < 500) {
      setToast(`⛔ デモ台帳に登録できませんでした (${res.data?.error || res.status})`);
      return;
    }
    const { tenant, stack_plan: plan } = res.data ?? {};
    if (res.status !== 201 || !tenant?.tenant_id || tenant.tenant_slug !== slug
        || tenant.stack_status !== "not_provisioned_by_demo" || tenant.isolation_mode !== mode
        || plan?.stack_name !== tenant.stack_name || typeof plan?.bicep_template_path !== "string"
        || plan.deployment_scope !== (mode === "DeploymentStamp" ? "subscription" : "resource_group")) {
      setToast(unconfirmed);
      return;
    }
    output.textContent = `テンプレート参照（未実行）: ${plan.bicep_template_path} (${plan.deployment_scope})`;
    const confirmation = `テナント ${name} をデモ台帳に登録しました。Azure は操作していません`;
    setToast(confirmation);
    try {
      await loadInitialContext();
    } catch (err) {
      if (isCurrent()) setToast(`${confirmation}。一覧の再取得エラー: ${err.message || err}`);
    }
  });

  document.getElementById("btn-sim-wasm").addEventListener("click", async () => {
    const pluginName = document.getElementById("wasm-plugin-select").value;
    const rawDelta = Number(document.getElementById("wasm-raw-delta").value || "0");
    const simTrap = document.getElementById("wasm-sim-trap").checked;
    const output = document.getElementById("wasm-sim-result");
    try {
      if (!Number.isInteger(rawDelta) || rawDelta < -2147483648 || rawDelta > 2147483647) {
        throw new Error("補正値には32ビット整数を指定してください");
      }
      const { status, data: r } = await apiFetch("/api/v1/plugins/simulate", {
        method: "POST",
        body: JSON.stringify({
          plugin_name: pluginName,
          raw_delta_override_bp: rawDelta,
          simulate_fuel_exhaustion: simTrap,
        }),
      });
      if (status !== 200) throw new Error(r?.error || status);
      if (r?.plugin_name !== pluginName || (r.raw_delta_bp !== null && !Number.isInteger(r.raw_delta_bp))
          || !Number.isFinite(r.clamped_delta_score) || !Number.isInteger(r.clamped_delta_bp)
          || !Number.isInteger(r.fuel_consumed) || !Number.isInteger(r.fuel_budget)
          || typeof r.trapped_or_timed_out !== "boolean" || typeof r.audit_reason_ja !== "string"
          || (r.trapped_or_timed_out && r.raw_delta_bp !== null)) {
        throw new Error("実行結果の応答形式が不正です");
      }
      const raw = r.raw_delta_bp === null
        ? (r.trapped_or_timed_out ? "実行中断（生出力なし）" : "実行結果なし")
        : `${r.raw_delta_bp} bp`;
      output.innerHTML = `
        <div><strong>プラグイン:</strong> <code>${escapeHtml(r.plugin_name)}</code> | 燃料消費: ${r.fuel_consumed} / ${r.fuel_budget} instructions</div>
        <div><strong>生出力:</strong> ${raw} → <strong>適用補正 (INV-WASM-05):</strong> <b style="color:#047857">${r.clamped_delta_bp} bp (${r.clamped_delta_score >= 0 ? "+" : ""}${r.clamped_delta_score.toFixed(3)})</b></div>
        <div><strong>監査説明:</strong> ${escapeHtml(r.audit_reason_ja)}</div>
      `;
    } catch (err) {
      output.textContent = `Wasm シミュレーションエラー: ${err.message || err}`;
    }
  });

  const { tenantViewSeq } = state;
  try {
    await loadInitialContext();
  } catch (err) {
    if (tenantViewSeq === state.tenantViewSeq) setToast(`初期表示エラー: ${err.message || err}`);
  }
  await loadFabricIqExample();
  await loadCopilotExample();
});
