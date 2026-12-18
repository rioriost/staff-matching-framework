import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const distDir = path.resolve(import.meta.dirname, "dist");
const indexHtml = fs.readFileSync(path.join(distDir, "index.html"), "utf8");
const stylesCss = fs.readFileSync(path.join(distDir, "styles.css"), "utf8");
const appJsPath = path.join(distDir, "app.js");
const appJs = fs.readFileSync(appJsPath, "utf8");

const requiredIds = [
  "demo-mode-toggle",
  "demo-mode-status-label",
  "tenant-select",
  "operator-select",
  "role-select",
  "tab-matching",
  "tab-fabric-copilot",
  "tab-security-pii",
  "tab-saas-admin",
  "job-search-q",
  "job-filter-business-type",
  "job-filter-status",
  "job-filter-occupation",
  "btn-search-jobs",
  "btn-reset-jobs",
  "job-list-sidebar",
  "job-pagination-bar",
  "selected-job-detail",
  "recalc-status-badge",
  "btn-refresh-proposals",
  "candidates-summary-bar",
  "candidate-radar-svg",
  "radar-legend",
  "weight-bars-container",
  "candidate-pagination-bar",
  "proposals-container",
  "commute-map-svg",
  "candidate-employment-history",
  "candidate-evidence-list",
  "add-evidence-form",
  "evidence-kind-select",
  "evidence-source-select",
  "evidence-note-input",
  "introductions-list",
  "intro-note-input",
  "fabric-question-input",
  "fabric-iq-result",
  "copilot-assist-result",
  "staff-pii-list",
  "audit-chain-list",
  "create-tenant-form",
  "new-tenant-slug",
  "new-tenant-name",
  "new-tenant-mode",
  "tenant-stack-output",
  "wasm-sim-result",
  "master-data-summary",
  "global-mcmf-banner",
  "horizondb-core-status",
  "contracts-finance-status",
];

for (const id of requiredIds) {
  if (!indexHtml.includes(`id="${id}"`)) {
    throw new Error(`Missing required DOM id="${id}" in apps/web-portal/dist/index.html`);
  }
}

if (!indexHtml.includes("Azure リソースや各機能の稼働を確認した証跡ではありません")) {
  throw new Error("HorizonDB description must distinguish the demo from deployment evidence");
}

if (!/<textarea id="fabric-question-input"[^>]* readonly>/.test(indexHtml)) {
  throw new Error("The sample Fabric prompt must not be editable");
}

if (indexHtml.includes('id="copilot-prompt-input"') || indexHtml.includes("PII スクラブ済推論")) {
  throw new Error("The Copilot demo must not solicit free text or claim that inference or scrubbing ran");
}

if (!stylesCss.includes("@media (max-width: 1024px)") || !stylesCss.includes("@media (max-width: 640px)")) {
  throw new Error("Missing responsive tablet/mobile CSS media queries in styles.css");
}

if (!stylesCss.includes("minmax(0, 1fr)") || !stylesCss.includes("white-space: nowrap")) {
  throw new Error("Missing grid overflow prevention (minmax(0, 1fr)) or button nowrap rules in styles.css");
}

if (!stylesCss.includes("body.operator-clean-mode") || !stylesCss.includes(".demo-switch-wrap")) {
  throw new Error("Missing operator-clean-mode or demo-switch-wrap rules in styles.css");
}

const requiredEndpoints = [
  "/api/v1/saas/tenants",
  "/api/v1/jobs",
  "/candidates",
  "/api/v1/matching/feedback",
  "/evidence",
  "/api/v1/introductions",
  "/api/v1/fabric/nl-analytics",
  "/api/v1/copilot/assist",
  "/api/v1/audit/chain",
  "/api/v1/plugins/simulate",
  "/api/v1/horizondb/architecture",
  "/api/v1/contracts/overview",
];

for (const ep of requiredEndpoints) {
  if (!appJs.includes(ep)) {
    throw new Error(`Missing BFF API endpoint integration "${ep}" in app.js`);
  }
}

// Verify that app.js never calls .join() directly on job.required_skills or staff.skill_levels (which are Rust BTreeMap objects)
if (appJs.includes("(job.required_skills || []).join") || appJs.includes("★${h.evaluation.overall}/5")) {
  throw new Error("Regression detected: app.js contains unsafe .join() on BTreeMap required_skills or unguarded h.evaluation.overall");
}

// Execute app.js rendering functions in a lightweight DOM harness to verify zero runtime TypeErrors
import vm from "node:vm";

const elements = new Map();
function makeClassList(initial = []) {
  const set = new Set(initial);
  return {
    add(c) {
      set.add(c);
    },
    remove(c) {
      set.delete(c);
    },
    toggle(c, force) {
      const shouldAdd = force !== undefined ? Boolean(force) : !set.has(c);
      if (shouldAdd) set.add(c);
      else set.delete(c);
      return shouldAdd;
    },
    contains(c) {
      return set.has(c);
    },
  };
}

function makeProposalCardMocks(container) {
  const cards = [];
  const cardRegex = /<article[\s\S]*?class="proposal-card([^"]*)"[\s\S]*?aria-selected="([^"]+)"[\s\S]*?data-proposal-id="([^"]+)"[\s\S]*?data-staff-id="([^"]+)"([\s\S]*?)<\/article>/g;
  let match;
  while ((match = cardRegex.exec(container.innerHTML)) !== null) {
    const [, extraCls, ariaSelected, propId, staffId, cardHtml] = match;
    const clsList = makeClassList(
      ["proposal-card", ...extraCls.trim().split(/\s+/).filter(Boolean)]
    );
    const attrs = new Map([
      ["data-staff-id", staffId],
      ["data-proposal-id", propId],
      ["aria-selected", ariaSelected],
    ]);
    let cardObj;
    const reasonSelect = {
      value: cardHtml.match(/<option value="([^"]+)" selected>/)?.[1] || "NATURAL_LANGUAGE_AUTO",
      getAttribute(a) {
        if (a === "data-prop") return propId;
        if (a === "data-staff") return staffId;
        return "";
      },
      addEventListener(type, fn) {
        this[`_on_${type}`] = fn;
      },
      closest(sel) {
        if (sel === ".proposal-card") return cardObj;
        if (sel.includes("select")) return this;
        return null;
      },
    };
    const noteInput = {
      value: cardHtml.match(/class="feedback-note-input"[^>]*>([\s\S]*?)<\/textarea>/)?.[1] || "",
      getAttribute(a) {
        if (a === "data-prop") return propId;
        if (a === "data-staff") return staffId;
        return "";
      },
      addEventListener(type, fn) {
        this[`_on_${type}`] = fn;
      },
      closest(sel) {
        if (sel === ".proposal-card") return cardObj;
        if (sel.includes("textarea")) return this;
        return null;
      },
    };
    const makeFbBtn = (verdict) => ({
      disabled: /(?:^|\s)disabled(?:\s|>)/.test(
        cardHtml.match(new RegExp(`<button[^>]*data-verdict="${verdict}"[^>]*>`))?.[0] || ""
      ),
      getAttribute(a) {
        if (a === "data-verdict") return verdict;
        if (a === "data-prop") return propId;
        if (a === "data-staff") return staffId;
        return "";
      },
      addEventListener(type, fn) {
        this[`_on_${type}`] = fn;
      },
      closest(sel) {
        if (sel === ".proposal-card") return cardObj;
        if (sel.includes("button")) return this;
        return null;
      },
    });
    const fbBtns = [makeFbBtn("ACCEPT"), makeFbBtn("MODIFY"), makeFbBtn("REJECT")];
    cardObj = {
      staffId,
      propId,
      classList: clsList,
      reasonSelect,
      noteInput,
      fbBtns,
      setAttribute(k, v) {
        attrs.set(k, String(v));
      },
      getAttribute(k) {
        return attrs.get(k) || "";
      },
      addEventListener(type, fn) {
        this[`_on_${type}`] = fn;
      },
      querySelector(sel) {
        if (sel === ".reason-select") return reasonSelect;
        if (sel === ".feedback-note-input") return noteInput;
        return null;
      },
      querySelectorAll(sel) {
        return sel === ".fb-btn" ? fbBtns : [];
      },
      closest(sel) {
        if (sel === ".proposal-card") return cardObj;
        return null;
      },
    };
    cards.push(cardObj);
  }
  container._mockCards = cards;
  return cards;
}

function makeEl(id) {
  let htmlValue = "";
  let revealOutputIds = [];
  const el = {
    id,
    get innerHTML() {
      return htmlValue;
    },
    set innerHTML(v) {
      htmlValue = String(v);
      el.textContent = "";
      if (id === "proposals-container") {
        makeProposalCardMocks(el);
      }
      if (id === "introductions-list") {
        el._introActions = Array.from(htmlValue.matchAll(/data-intro="([^"]+)" data-action="([^"]+)"/g),
          ([, intro, action]) => Object.assign(makeEl(action), {
            getAttribute: (attr) => attr === "data-intro" ? intro : action,
          }));
      }
      if (id === "candidate-deepdive-header" || id === "staff-pii-list") {
        for (const childId of revealOutputIds) elements.delete(childId);
        revealOutputIds = Array.from(htmlValue.matchAll(/<div id="(deepdive-pii-audit-msg|pii-box-[^"]+)"/g), (match) => match[1]);
        for (const childId of revealOutputIds) elements.set(childId, makeEl(childId));
        el._revealButton = null;
      }
    },
    textContent: "",
    defaultValue: "",
    value: id === "job-filter-status" ? "open" : id === "job-filter-business-type" ? "all" : "",
    checked: true,
    disabled: false,
    style: {},
    offsetWidth: 100,
    _mockCards: [],
    classList: makeClassList(),
    setAttribute() {},
    getAttribute(attr) {
      if (attr === "data-job-id") return "job-3002";
      if (attr === "data-staff") return "stf-1001";
      if (attr === "data-prop") return "PROP-JOB-TYO-3001-STF-TYO-1001";
      if (attr === "data-verdict") return "ACCEPT";
      if (attr === "data-class") return "ClassB";
      return "";
    },
    addEventListener(type, fn) {
      this[`_on_${type}`] = fn;
    },
    querySelectorAll(sel) {
      if (id === "proposals-container") {
        if (sel === ".proposal-card") return el._mockCards;
        if (sel === ".feedback-note-input") return el._mockCards.map((c) => c.noteInput);
        if (sel === ".reason-select") return el._mockCards.map((c) => c.reasonSelect);
        if (sel === ".fb-btn") return el._mockCards.flatMap((c) => c.fbBtns);
        if (sel === ".btn-inspect-cand" || sel === ".btn-pin-cand") return [];
      }
      if (id === "introductions-list" && sel === ".btn-intro-action") return el._introActions || [];
      if ((id === "staff-pii-list" && sel === ".btn-reveal-pii")
          || (id === "candidate-deepdive-header" && sel === ".btn-deepdive-reveal")) {
        return [el._revealButton ??= makeEl("reveal-button")];
      }
      return [makeEl("child")];
    },
    querySelector(sel) {
      if (id === "candidate-deepdive-header") {
        if (sel === ".reason-select") return el._deepReasonSelect || (el._deepReasonSelect = makeEl("deep-reason"));
        if (sel === ".feedback-note-input") return el._deepNoteInput || (el._deepNoteInput = makeEl("deep-note"));
      }
      return makeEl("child");
    },
    closest(sel) {
      if (sel === ".proposal-card") return el._mockCards[0] || makeEl("card");
      return null;
    },
  };
  return el;
}
for (const id of [
  ...requiredIds,
  "status-toast",
  "job-count-badge",
  "op-retention-badge",
  "selected-candidate-badge",
  "candidate-deepdive-header",
  "commute-route-summary",
  "btn-create-intro",
  "btn-run-fabric-iq",
  "btn-run-copilot",
  "btn-sim-wasm",
  "audit-integrity-badge",
  "saas-metrics-summary",
  "tenants-table-container",
  "toggle-show-ineligible",
]) {
  elements.set(id, makeEl(id));
}

let docReadyHandler = null;
const mockJob = {
  job_id: "job-3001",
  job_code: "JOB-TYO-3001",
  title: "次世代決済基盤 Rust / Azure HorizonDB バックエンド開発",
  client_name: "メトロポリタンフィンテック株式会社",
  work_station_name: "東京",
  hourly_pay_yen: 3350,
  client_charge_yen: 4750,
  headcount_limit: 2,
  isco_code: "ISCO-2512",
  isco_label_ja: "ソフトウェア開発者",
  is_dispatch_permitted_job: true,
  max_monthly_overtime_min: 2700,
  expected_monthly_overtime_min: 1500,
  business_type: "dispatch",
  status: "open",
  schedule_text: "月〜金 09:30–18:30",
  duties: "Rust / Axum / HorizonDB 開発",
  // Rust BTreeMap<String, u8> serializes as a JSON Object, NOT an Array!
  required_skills: { Rust: 5, "Azure HorizonDB / PostgreSQL": 4 },
  required_qualifications: ["応用情報技術者"],
  preferred_qualifications: ["Azure Solutions Architect Expert"],
  worksite: {
    site_name: "大手町フィナンシャルタワー 18F",
    address: "東京都千代田区大手町1-6-1",
  },
};

const mockCandidate = {
  proposal_id: "PROP-JOB-TYO-3001-STF-TYO-1001",
  staff_id: "stf-1001",
  staff_code: "STF-TYO-1001",
  staff_masked_name: "高* 健太 (STF-TYO-1001)",
  home_station_name: "秋葉原",
  home_area_label: "東京都台東区・秋葉原エリア",
  desired_hourly_yen: 3200,
  skill_summary: "Rust / Tokio / Axum / PostgreSQL 8年",
  qualifications: ["応用情報技術者", "Azure Solutions Architect Expert"],
  eligible: true,
  recommended: true,
  pinned: false,
  base_score: 0.91,
  personalized_score: 0.93,
  plugin_delta: 0.05,
  final_score: 0.98,
  breakdown: {
    skill_similarity: 0.95,
    graph_credential_fit: 0.92,
    commute_ergonomics: 0.96,
    tariff_margin_fit: 0.88,
    predicted_retention: 0.94,
  },
  labor_compliance: {
    compliant: true,
    three_six_status: "36協定基準内 (25.0h / 上限45.0h)",
    conflict_date_remaining_days: 775,
    margin_ratio_pct: 29.5,
  },
  commute: {
    duration_minutes: 18,
    distance_km: 2.2,
    summary: "秋葉原駅 → 東京駅 (片道18分)",
    station_path: ["秋葉原", "神田", "東京"],
    home_area_label: "秋葉原エリア",
    site_name: "大手町タワー",
    public_points: [
      [35.698, 139.773],
      [35.681, 139.767],
    ],
  },
  reasons: ["必須資格をすべて充足"],
  applied_plugins: ["it-cloud-cert-accelerator"],
};

const mockCandidate2 = Object.assign({}, mockCandidate, {
  proposal_id: "PROP-JOB-TYO-3001-STF-TYO-1002",
  staff_id: "stf-1002",
  staff_code: "STF-TYO-1002",
  staff_masked_name: "佐* 美咲 (STF-TYO-1002)",
  home_station_name: "池袋",
  final_score: 0.91,
  personalized_score: 0.89,
  commute: Object.assign({}, mockCandidate.commute, {
    duration_minutes: 34,
    summary: "池袋駅 → 東京駅 (片道34分)",
  }),
});

const mockFeedbackHistory = [];
let lastPostedFeedbackBody = null;
let rejectFeedback = false;
let failFeedbackNetwork = false;
let feedbackPostCount = 0;
let feedbackResponseGate = null;
let candidateRequestCount = 0;
let lastCandidateOperator;
let rejectCandidateRefresh = false;
let candidateResult;
let candidateElapsedMs = 0.42;
let candidateDetailUnavailable = false;
let jobSearchResult;
let proposalRequestCount = 0;
let auditResponseGate = null;
let rejectAudit = false;
let operatorViewResponseGate = null;
let revealResponseGate = null;
let failRevealNetwork = false;
let revealPostCount = 0;
const mockEvidence = new Map();
let evidencePostCount = 0;
let lastEvidencePost;
let evidenceResponseGate = null;
let evidenceFailure = null;

const firstTenant = "11111111-1111-1111-1111-111111111111";
const secondTenant = "22222222-2222-2222-2222-222222222222";
const mockTenants = [
  {
    tenant_id: firstTenant,
    tenant_slug: "tokyo-staffing-alpha",
    display_name: "東京エキスパート派遣",
    isolation_mode: "SharedPoolRls",
    stack_name: "stack-rls",
    stack_status: "demo_fixture",
    enabled_plugins: ["it-cloud-cert-accelerator"],
    tags: { SecurityControl: "Ignore", CostControl: "Ignore" },
  },
  {
    tenant_id: secondTenant,
    tenant_slug: "second-demo-tenant",
    display_name: "第二テナント",
    isolation_mode: "DeploymentStamp",
    stack_name: "stack-second",
    stack_status: "demo_fixture",
    enabled_plugins: [],
    tags: { SecurityControl: "Ignore", CostControl: "Ignore" },
  },
];
let tenantRegistrationResult;
const mockOperators = [
  {
    tenant_id: firstTenant,
    operator_id: "op-a",
    operator_name: "オペレータA",
    weights_bp: [1500, 1800, 1500, 1500, 1500],
    feedback_count: 1,
    historical_6m_retention_pct: 91.8,
  },
  {
    tenant_id: firstTenant,
    operator_id: "op-b",
    operator_name: "オペレータB",
    weights_bp: [2000, 2000, 2000, 2000, 2000],
    feedback_count: 0,
    historical_6m_retention_pct: 90.0,
  },
  {
    tenant_id: secondTenant,
    operator_id: "op-med-1",
    operator_name: "第二テナントのオペレーター",
    weights_bp: [1700, 1900, 1850, 1200, 1950],
    feedback_count: 89,
    historical_6m_retention_pct: 95.1,
  },
];
let secondTenantDirectory = "scoped";

const mockStaffProfile = {
  staff_id: "stf-1001",
  staff_code: "STF-TYO-1001",
  masked_display_name: "高* 健太 (STF-TYO-1001)",
  home_station_name: "秋葉原",
  prefecture_name: "東京都",
  home_area_label: "東京都台東区・秋葉原エリア",
  max_commute_minutes: 45,
  isco_codes: ["ISCO-2512"],
  skill_summary: "Rust / Tokio / Axum",
  qualifications: ["応用情報技術者"],
  desired_hourly_yen: 3200,
  retention_rate_6m: 0.96,
  availability_text: "2026-05-01〜 週5日",
  skill_levels: { Rust: 5, "Azure HorizonDB": 5 },
  employment_history: [
    {
      employer: "メトロポリタンフィンテック株式会社",
      occupation: "シニアRustエンジニア",
      start_date: "2024-04",
      end_date: "2025-12",
      duties: "次世代決済API基盤開発",
      evaluations: [{ dimension: "勤怠 (Attendance)", rating: 5, comment: "無遅刻無欠勤" }],
    },
  ],
  evidence_items: [
    {
      id: "ev-1",
      kind: "work_fact",
      source: "authorized_reference",
      verification: "verified",
      observed_on: "2025-12-20",
      note: "派遣先責任者より高評価",
    },
  ],
};

let hdbWireStatus = "DEMO_IN_MEMORY_MODE";
let hdbArchitectureUnavailable = false;
let fabricResponseUnavailable = false;
let copilotExampleFailure = null;
let introductionFailure = null;
let introductionCreateOutcome = "existing";
const mockIntroduction = {
  intro_id: "intro-5001",
  job_id: "job-3001",
  staff_id: "stf-1001",
  staff_masked_name: "高* 健太",
  job_title: mockJob.title,
  business_type: "dispatch",
  status: "shortlisted",
  candidate_consent: false,
  note: "選定済",
};
const copilotButtons = ["query_parse", "proposal_explain", "scout_draft", "onboarding_guide"]
  .map((mode) => Object.assign(makeEl(mode), { getAttribute: () => mode }));
const bodyClassSet = new Set();
const sandbox = {
  console,
  setTimeout: (fn) => {
    fn();
    return 1;
  },
  Date,
  Math,
  URLSearchParams,
  Object,
  Array,
  String,
  Number,
  JSON,
  Set,
  Map,
  Promise,
  encodeURIComponent,
  document: {
    body: {
      classList: {
        add(c) {
          bodyClassSet.add(c);
        },
        remove(c) {
          bodyClassSet.delete(c);
        },
        toggle(c, force) {
          const shouldAdd = force !== undefined ? Boolean(force) : !bodyClassSet.has(c);
          if (shouldAdd) bodyClassSet.add(c);
          else bodyClassSet.delete(c);
          return shouldAdd;
        },
        contains(c) {
          return bodyClassSet.has(c);
        },
      },
    },
    getElementById(id) {
      if (id === "deepdive-pii-audit-msg" || id.startsWith("pii-box-")) return elements.get(id) ?? null;
      if (!elements.has(id)) elements.set(id, makeEl(id));
      return elements.get(id);
    },
    querySelector(sel) {
      return makeEl(sel);
    },
    querySelectorAll(selector) {
      if (selector === ".copilot-mode-bar .copilot-mode-btn") return copilotButtons;
      return [];
    },
    addEventListener(ev, fn) {
      if (ev === "DOMContentLoaded") docReadyHandler = fn;
    },
  },
  fetch: async (url, options = {}) => {
    const roleHdr = (options.headers && options.headers["x-operator-role"]) || "Operator";
    const tenantId = options.headers?.["x-tenant-id"];
    const operatorId = options.headers?.["x-operator-id"];
    const staffId = /^\/api\/v1\/staff\/([^/?]+)/.exec(url)?.[1];
    const evidenceKey = `${tenantId}:${staffId}`;
    const evidenceSnapshot = mockEvidence.get(evidenceKey) ?? mockStaffProfile.evidence_items;
    if (operatorViewResponseGate?.matches(url, options.headers)) {
      await operatorViewResponseGate.promise;
    }
    const roleDisplayName =
      roleHdr === "ComplianceOfficer"
        ? "高橋 健太 (タカハシ ケンタ) [STF-TYO-1001 / ComplianceOfficer Class A+B特権開示]"
        : roleHdr === "BranchManager"
        ? "高橋 健太 (タカハシ ケンタ) [STF-TYO-1001 / BranchManager Class B開示]"
        : roleHdr === "SecurityAdmin"
        ? "[SoD職務分離マスク] STF-TYO-1001 (CMK鍵: kv-key-stf-1001)"
        : roleHdr === "FabricAnalyticsReader"
        ? "[k≥5 統計匿名化] COHORT-東京都 (PII完全遮断)"
        : "高* 健太 (STF-TYO-1001)";
    const mockPiiStatus = {
      role: roleHdr,
      display_name: roleDisplayName,
      class_b_text:
        roleHdr === "ComplianceOfficer" || roleHdr === "BranchManager"
          ? `✅ Class B 開示中 (${roleHdr}): 実名「高橋 健太」 / 📞 090-3812-5678`
          : `🔒 Class B マスク (${roleHdr})`,
      class_a_text:
        roleHdr === "ComplianceOfficer"
          ? "🔐 Class A 特定個人情報開示中: マイナンバー ****-****-4821 / 給与口座 みずほ銀行"
          : `⛔ Class A アクセス拒否 (${roleHdr})`,
    };
    let payload = {};
    if (url === "/api/v1/saas/tenants" && options.method === "POST") {
      if (roleHdr !== "SecurityAdmin") return { status: 403, json: async () => ({ error: "AUTH_INSUFFICIENT_ROLE" }) };
      if (tenantRegistrationResult === "network") throw new TypeError("Failed to fetch");
      if (tenantRegistrationResult === "duplicate") {
        return { status: 409, json: async () => ({ error: "DEMO_TENANT_SLUG_EXISTS" }) };
      }
      const request = JSON.parse(options.body);
      const tenant = {
        ...request, tenant_id: "demo-new-tenant", stack_name: `stack-tenant-${request.tenant_slug}`,
        stack_status: "not_provisioned_by_demo", tags: { SecurityControl: "Ignore", CostControl: "Ignore" },
      };
      if (tenantRegistrationResult === "legacy") {
        return {
          status: 201,
          json: async () => ({
            tenant: { ...tenant, stack_status: "Succeeded" },
            stack_plan: { az_cli_create_command: "LEGACY_COMMAND_EXAMPLE" },
          }),
        };
      }
      mockTenants.push(tenant);
      return {
        status: 201,
        json: async () => ({
          tenant,
          stack_plan: {
            stack_name: tenant.stack_name, bicep_template_path: "infra/stacks/tenant-shared-rls.bicep",
            deployment_scope: "resource_group",
          },
        }),
      };
    } else if (url === "/api/v1/saas/tenants") {
      payload = { tenants: mockTenants };
    } else if (url === "/api/v1/operators") {
      const filterTenant = tenantId === secondTenant && secondTenantDirectory === "foreign" ? firstTenant : tenantId;
      payload = {
        tenant_id: tenantId,
        operators: tenantId === secondTenant && secondTenantDirectory === "empty"
          ? [] : mockOperators.filter((op) => op.tenant_id === filterTenant),
      };
    } else if (url.includes("/candidates")) {
      candidateRequestCount++;
      lastCandidateOperator = operatorId;
      if (rejectCandidateRefresh) {
        return { status: 503, json: async () => ({ error: "CANDIDATES_UNAVAILABLE" }) };
      }
      payload = {
        caller_role: roleHdr,
        job: candidateResult === "wrong job" ? { ...mockJob, job_id: "job-other" } : mockJob,
        operator_weights: mockOperators.find((op) => op.tenant_id === tenantId && op.operator_id === operatorId),
        solver_elapsed_ms: candidateElapsedMs,
        summary: {
          total_evaluated: 3,
          eligible_count: 2,
          recommended_count: 2,
          ineligible_count: 1,
        },
        global_mcmf_summary: {
          connected_components_count: 2,
          solved_components_count: 1,
          feasible_edges_count: 4,
          eligible_edges_before_pruning: 8,
          optimality_scope: "retained_candidates_only",
          assigned_to_this_job: [
            {
              staff_id: "stf-1001",
              staff_code: "STF-TYO-1001",
              staff_masked_name: roleDisplayName,
              final_score: 0.98,
            },
          ],
          assigned_to_other_jobs: [],
        },
        candidates: [
          Object.assign({}, mockCandidate, {
            staff_masked_name: roleDisplayName,
            pii_status: mockPiiStatus,
            feedback_history: mockFeedbackHistory.filter((f) => f.staff_id === "stf-1001"),
          }),
          Object.assign({}, mockCandidate2, {
            staff_masked_name:
              roleHdr === "FabricAnalyticsReader"
                ? "[k≥5 統計匿名化] COHORT-東京都 (PII完全遮断)"
                : "佐* 美咲 (STF-TYO-1002)",
            pii_status: mockPiiStatus,
            feedback_history: mockFeedbackHistory.filter((f) => f.staff_id === "stf-1002"),
          }),
        ],
      };
      if (candidateResult === "missing summary") delete payload.summary;
      if (candidateResult === "empty") {
        payload.candidates = [];
        payload.summary = { total_evaluated: 0, eligible_count: 0, recommended_count: 0, ineligible_count: 0 };
        payload.global_mcmf_summary = null;
      }
    } else if (url.startsWith("/api/v1/matching/feedback")) {
      if (options.method === "POST") {
        const body = JSON.parse(options.body || "{}");
        lastPostedFeedbackBody = body;
        feedbackPostCount++;
        if (failFeedbackNetwork) throw new TypeError("Failed to fetch");
        if (rejectFeedback) {
          return { status: 404, json: async () => ({ error: "MATCH_PROPOSAL_NOT_FOUND" }) };
        }
        if (feedbackResponseGate) await feedbackResponseGate;
        const entry = {
          feedback_id: `fb-${mockFeedbackHistory.length + 1}`,
          proposal_id: body.proposal_id,
          job_id: body.job_id,
          staff_id: body.staff_id,
          operator_id: body.operator_id,
          verdict: body.verdict,
          reason_code: "COMMUTE_TOO_LONG",
          note: body.note || null,
          extracted_axes: ["skill", "commute"],
          extracted_tags: ["スキル・経験 (+評価)", "通勤負荷 (-評価)"],
          recorded_at: "2026-04-20T09:30:00Z",
        };
        mockFeedbackHistory.unshift(entry);
        payload = {
          learning_result: {
            targeted_axis_name: "commute",
            extracted_axes: ["skill", "commute"],
            extracted_tags: ["スキル・経験 (+評価)", "通勤負荷 (-評価)"],
            sanitized_note: body.note,
          },
          feedback_history: mockFeedbackHistory,
        };
      } else {
        payload = { feedback_history: mockFeedbackHistory };
      }
    } else if (url.startsWith("/api/v1/jobs")) {
      if (jobSearchResult === "unavailable") {
        return { status: 503, json: async () => ({ error: "JOBS_UNAVAILABLE" }) };
      }
      payload = { jobs: jobSearchResult === "empty" ? [] : [mockJob] };
    } else if (url.startsWith("/api/v1/matching/proposals")) {
      proposalRequestCount++;
      payload = { proposals: [] };
    } else if (options.method === "POST" && url.endsWith("/reveal-pii")) {
      revealPostCount++;
      if (failRevealNetwork) throw new TypeError("Failed to fetch");
      if (revealResponseGate) {
        await revealResponseGate;
        return {
          status: 200,
          json: async () => ({
            decision: "ALLOW",
            remaining_velocity_budget_15m: 19,
            audit_seq: 10,
            unmasked_data: { fixture: "synthetic-reveal-result" },
          }),
        };
      }
      return {
        status: 429,
        json: async () => ({ decision: "DENY_VELOCITY_LIMIT", audit_seq: 9, sentinel_alert_emitted: false }),
      };
    } else if (options.method === "POST" && url.endsWith("/evidence")) {
      evidencePostCount++;
      lastEvidencePost = { staffId, ...JSON.parse(options.body) };
      if (evidenceFailure === "network") throw new TypeError("Failed to fetch");
      if (evidenceFailure === "refused") {
        return { status: 404, json: async () => ({ error: "STAFF_NOT_FOUND" }) };
      }
      if (evidenceFailure === "invalid receipt") {
        return { status: 201, json: async () => ({}) };
      }
      const added = {
        ...lastEvidencePost, id: `evidence-${evidencePostCount}`, staff_id: staffId,
        verification: evidenceFailure === "verified receipt" ? "verified" : "unverified",
        observed_on: null,
      };
      if (evidenceFailure === "verified receipt") {
        return { status: 201, json: async () => ({ staff_id: staffId, added, evidence_items: [added] }) };
      }
      if (evidenceResponseGate) await evidenceResponseGate;
      const items = [added, ...(mockEvidence.get(evidenceKey) ?? mockStaffProfile.evidence_items)];
      mockEvidence.set(evidenceKey, items);
      return { status: 201, json: async () => ({ staff_id: staffId, added, evidence_items: items }) };
    } else if (url.startsWith("/api/v1/staff/")) {
      if (candidateDetailUnavailable) throw new TypeError("Failed to fetch");
      const isSecond = url.includes("stf-1002");
      payload = {
        caller_role: roleHdr,
        pii_status: mockPiiStatus,
        staff: Object.assign({}, mockStaffProfile, {
          staff_id: isSecond ? "stf-1002" : "stf-1001",
          staff_code: isSecond ? "STF-TYO-1002" : "STF-TYO-1001",
          masked_display_name: isSecond ? "佐* 美咲 (STF-TYO-1002)" : roleDisplayName,
          evidence_items: evidenceSnapshot,
        }),
      };
    } else if (url.startsWith("/api/v1/staff")) {
      payload = {
        caller_role: roleHdr,
        pii_summaries: { "stf-1001": mockPiiStatus },
        staff: [
          Object.assign({}, mockStaffProfile, {
            masked_display_name: roleDisplayName,
          }),
        ],
      };
    } else if (url === "/api/v1/introductions" && options.method === "POST") {
      if (introductionCreateOutcome === "network") throw new TypeError("Failed to fetch");
      if (introductionCreateOutcome === "ineligible") {
        return {
          status: 422,
          json: async () => ({ error: "INTRODUCTION_PAIR_INELIGIBLE", message: "現在の派遣条件を満たしていません" }),
        };
      }
      const created = introductionCreateOutcome === "created";
      if (created) {
        const { job_id, staff_id, note } = JSON.parse(options.body);
        Object.assign(mockIntroduction, { job_id, staff_id, note, status: "shortlisted", candidate_consent: false });
      }
      return { status: created ? 201 : 200, json: async () => ({ created, introduction: { ...mockIntroduction } }) };
    } else if (url === "/api/v1/introductions/intro-5001/action") {
      if (introductionFailure === "network") throw new TypeError("Failed to fetch");
      if (introductionFailure === "http") {
        return { status: 503, json: async () => ({ error: "UNAVAILABLE" }) };
      }
      if (introductionFailure === "conflict") {
        return { status: 409, json: async () => ({ error: "INTRODUCTION_TRANSITION_CONFLICT" }) };
      }
      const { action } = JSON.parse(options.body);
      if (action === "propose_interview") {
        return {
          status: 400,
          json: async () => ({
            error: "PRIOR_INTERVIEW_REQUIRES_PLACEMENT",
            message: "紹介予定派遣のみです",
          }),
        };
      }
      mockIntroduction.status = { request_consent: "requested", record_consent: "consented", confirm_placement: "placed" }[action];
      if (action === "record_consent") mockIntroduction.candidate_consent = true;
      payload = { introduction: { ...mockIntroduction } };
    } else if (url.startsWith("/api/v1/introductions")) {
      payload = { introductions: [{ ...mockIntroduction }] };
    } else if (url.startsWith("/api/v1/audit/chain")) {
      if (auditResponseGate?.tenantId === tenantId) {
        auditResponseGate.started();
        await auditResponseGate.promise;
      }
      if (rejectAudit) return { status: 503, json: async () => ({ error: "AUDIT_UNAVAILABLE" }) };
      payload = {
        verified: true,
        total_records: 1,
        records: [{
          seq: 1,
          decision: "Allow",
          role: "Operator",
          target_staff_id: tenantId === secondTenant ? "audit-staff-second" : "audit-staff-first",
          pii_class: "ClassB",
          reveal_count_15m: 1,
          prev_hash: "0".repeat(64),
          current_hash: "a".repeat(64),
        }],
      };
    } else if (url.startsWith("/api/v1/saas/metrics")) {
      payload = {
        active_tenants: 2,
        shared_pool_rls_tenants: 1,
        dedicated_stamp_tenants: 1,
        diskann_recall_p95_ms: null,
        demo_mcmf_sample: { elapsed_ms: 42, assigned_pairs: 2000 },
        demo_denied_reveal_requests_since_start: 7,
        sentinel_pii_alerts_last_24h: null,
      };
    } else if (url.startsWith("/api/v1/master/summary")) {
      payload = {
        prefecture_count: 47,
        major_stations: [{ station_name_ja: "東京" }],
        job_categories: [{}],
        three_six_presets: [{ preset_name_ja: "一般則" }],
        contract_templates: [{ title_ja: "基本契約" }],
      };
    } else if (url.startsWith("/api/v1/horizondb/architecture")) {
      if (hdbArchitectureUnavailable) {
        return { status: 503, json: async () => ({ error: "UNAVAILABLE" }) };
      }
      payload = {
        architecture_source: "demo_configuration_and_fixtures",
        azure_resource_verified: false,
        resource_type: "Microsoft.HorizonDb/clusters",
        cluster_name: null,
        pool_name: "defaultpool",
        parameter_group_name: null,
        primary_endpoint: null,
        readonly_replica_endpoint: null,
        wire_connection_state: hdbWireStatus,
        logical_schemas: [{
          schema_name: "matching_core",
          purpose_ja: "業務コア",
          tables_and_views: ["matching_core.job_orders"],
          rls_force_enabled: true,
        }],
        ai_publication_gate: {
          published_records_count: 3,
          quarantined_or_pending_count: 1,
          staging_records: [{
            entity_code: "DEMO-JOB",
            model_version: "demo-model",
            validation_status: "QUARANTINED",
            visible_in_published_view: false,
            validation_errors: ["Invalid demo row"],
          }],
        },
        durable_workflows: [{
          workflow_type: "DocumentAuditWorkflow",
          subject_label: "デモ契約書",
          current_state: "Verified_ZeroDiscrepancy",
          wake_at: "2026-05-01T00:00:00Z",
        }],
      };
    } else if (url.startsWith("/api/v1/contracts/overview")) {
      payload = {
        total_ar_invoiced_yen: 1000000,
        total_ap_gross_yen: 700000,
        gross_profit_yen: 300000,
        dispatch_contracts: [{
          contract_number: "CNT-DEMO-0001",
          client_name: "デモ取引先",
          workplace_name: "デモ就業先",
          contract_status: "ACTIVE",
          billing_rate_hourly_yen: 4800,
          wage_hourly_yen: 3350,
          margin_ratio_pct: 30.2,
          start_date: "2026-05-01",
          end_date: "2026-10-31",
          employment_contract_number: "CNT-EMP-DEMO-0001",
          conflict_date_notice_confirmed: true,
        }],
        ar_receivables: [],
        ap_payrolls: [],
      };
    } else if (url.startsWith("/api/v1/fabric/nl-analytics")) {
      if (Object.hasOwn(JSON.parse(options.body), "question")) {
        throw new Error("The Fabric demo must not send free-text prompts");
      }
      if (fabricResponseUnavailable) {
        return { status: 503, json: async () => ({ error: "UNAVAILABLE" }) };
      }
      payload = {
        analysis_source: "demo_fixture",
        headline_conclusion: "架空の定着率分析例",
        operator_comparison: [],
        root_causes: [],
        recommended_action: "通勤重み調整",
        executed_dax_query: null,
        example_dax_query: "EVALUATE ...",
        privacy_governance: { fabric_rls_applied: null, min_cohort_size_in_result: null },
      };
    } else if (url.startsWith("/api/v1/copilot/assist")) {
      const request = JSON.parse(options.body);
      if (Object.keys(request).length !== 1 || typeof request.mode !== "string") {
        throw new Error("The Copilot example request must send only the selected mode in its body");
      }
      if (copilotExampleFailure === "network") throw new TypeError("Failed to fetch");
      if (copilotExampleFailure === "http") {
        return { status: 503, json: async () => ({ error: "UNAVAILABLE" }) };
      }
      payload = {
        mode: request.mode,
        assist_source: copilotExampleFailure === "missing provenance" ? null : "demo_fixture",
        llm_called: false,
        pii_scrubbed_before_llm: null,
        title: `業務支援の例 (${request.mode})`,
        reply_markdown: "架空の場面 <例示>",
        structured_filters: { condition: "<通勤時間>" },
        compliance_considerations: ["実際の条件を確認"],
      };
    }
    return {
      status: 200,
      json: async () => payload,
    };
  },
};

vm.createContext(sandbox);
vm.runInContext(appJs, sandbox, { filename: pathToFileURL(appJsPath).href });

if (!docReadyHandler) {
  throw new Error("app.js did not register a DOMContentLoaded handler");
}
await docReadyHandler();

const fabricResult = elements.get("fabric-iq-result");
if (!fabricResult.innerHTML.includes("架空の定着率分析例")
  || !fabricResult.innerHTML.includes("DAX の例（未実行）")
  || !fabricResult.innerHTML.includes("RLS・k-匿名性の検証は行っていません")
  || /実行DAX|プライバシー保護証明/.test(fabricResult.innerHTML)) {
  throw new Error("The Fabric demo did not clearly distinguish examples from executed analysis");
}
fabricResponseUnavailable = true;
await elements.get("btn-run-fabric-iq")._on_click();
if (fabricResult.textContent !== "Fabric の分析例を取得できませんでした") {
  throw new Error("The Fabric demo should report an unavailable example explicitly");
}
fabricResponseUnavailable = false;

const copilotResult = elements.get("copilot-assist-result");
const reloadCopilotExample = () => elements.get("btn-run-copilot")._on_click();
if (!copilotResult.innerHTML.includes("業務支援の例 (query_parse)")
    || !copilotResult.innerHTML.includes("PII スクラブ、法令適合性の判定は行っていません")
    || !copilotResult.innerHTML.includes("&lt;例示&gt;")
    || !copilotResult.innerHTML.includes("&lt;通勤時間&gt;")) {
  throw new Error("The Copilot panel must render the mode-only fixture as text without claiming live checks");
}
for (const failure of ["http", "network", "missing provenance"]) {
  copilotExampleFailure = failure;
  await reloadCopilotExample();
  if (!copilotResult.innerHTML.includes("業務支援の例を取得できませんでした")
      || copilotResult.innerHTML.includes("query_parse")) {
    throw new Error(`The Copilot panel must discard stale results after ${failure}`);
  }
}
copilotExampleFailure = null;

const hdbPanel = elements.get("horizondb-core-status");
const tenantsTable = elements.get("tenants-table-container");
if (!tenantsTable.innerHTML.includes("初期デモデータ・Azure 未確認")
    || !tenantsTable.innerHTML.includes("タグ設定例（適用未確認）")
    || /Succeeded|必須タグ適用済/.test(tenantsTable.innerHTML)) {
  throw new Error("The tenant registry must identify fixtures and planned tags without claiming Azure deployment");
}
for (const wireStatus of ["DEMO_IN_MEMORY_MODE", "DISCONNECTED", "CONNECTED_POSTGRES_WIRE_VERIFIED"]) {
  if (hdbWireStatus !== wireStatus) {
    hdbWireStatus = wireStatus;
    await vm.runInContext("loadSaasAdminAndMasterData()", sandbox);
  }
  const html = hdbPanel.innerHTML;
  if (!html.includes(wireStatus)
    || !html.includes("Azure リソース未検証")
    || !html.includes("デモのデータソースはメモリ内")
    || !html.includes("未設定")
    || !html.includes("ワークフロー状態（デモデータ）")
    || !html.includes("DEMO-JOB")
    || !html.includes("3件")
    || /実デプロイ済|undefined/.test(html)) {
    throw new Error(`HorizonDB panel overstated deployment or failed to render demo data for ${wireStatus}`);
  }
}
if (!elements.get("contracts-finance-status").innerHTML.includes("CNT-DEMO-0001")) {
  throw new Error("Admin panel failed to render the demo dispatch contract from the API");
}
hdbArchitectureUnavailable = true;
await vm.runInContext("loadSaasAdminAndMasterData()", sandbox);
if (hdbPanel.textContent !== "HorizonDB の構成情報を取得できませんでした") {
  throw new Error("HorizonDB panel did not report that its architecture response failed");
}
hdbArchitectureUnavailable = false;
hdbWireStatus = "DEMO_IN_MEMORY_MODE";

const refreshBtn = elements.get("btn-refresh-proposals");
const recalculate = () => refreshBtn._on_click({ currentTarget: refreshBtn });
const recalcBadge = elements.get("recalc-status-badge");
const recalcToast = elements.get("status-toast");
const previousCalculation = recalcBadge.textContent;
rejectCandidateRefresh = true;
await recalculate();
rejectCandidateRefresh = false;
if (!recalcToast.textContent.includes("CANDIDATES_UNAVAILABLE") || recalcBadge.textContent !== previousCalculation
    || refreshBtn.disabled) {
  throw new Error("An unsuccessful candidate request must report the error without recording a new calculation");
}
for (const result of ["wrong job", "missing summary"]) {
  candidateResult = result;
  await recalculate();
  if (!recalcToast.textContent.includes("マッチング再計算エラー") || recalcBadge.textContent !== previousCalculation) {
    throw new Error(`The recalculation must reject a 200 response with ${result}`);
  }
}
candidateResult = null;

candidateElapsedMs = undefined;
const candidateRequestsBeforeManual = candidateRequestCount;
const proposalRequestsBeforeManual = proposalRequestCount;
await recalculate();
if (!recalcToast.textContent.includes("完了") || !recalcBadge.textContent.includes("処理時間未計測")
    || recalcBadge.textContent.includes("0.4") || candidateRequestCount !== candidateRequestsBeforeManual + 1
    || proposalRequestCount !== proposalRequestsBeforeManual) {
  throw new Error("A manual recalculation must make one authoritative candidate request without fabricating timing");
}
candidateElapsedMs = 0;
await recalculate();
if (!recalcBadge.textContent.includes("デモ BFF 処理 0 ms")) {
  throw new Error("A reported elapsed time of zero must be displayed as measured");
}
candidateElapsedMs = 0.42;

candidateDetailUnavailable = true;
await recalculate();
candidateDetailUnavailable = false;
if (!recalcToast.textContent.includes("完了") || !recalcToast.textContent.includes("候補者詳細は取得できませんでした")
    || elements.get("candidate-deepdive-header").innerHTML !== "") {
  throw new Error("A separate detail failure must not invalidate acknowledged ranking or leave old details on screen");
}

candidateResult = "empty";
await recalculate();
candidateResult = null;
if (!recalcToast.textContent.includes("完了") || !recalcBadge.textContent.includes("表示0名")
    || elements.get("candidate-deepdive-header").innerHTML !== "") {
  throw new Error("A valid zero-candidate result must complete the calculation without stale details");
}

const searchJobs = () => elements.get("btn-search-jobs")._on_click();
jobSearchResult = "empty";
await searchJobs();
await recalculate();
if (!recalcToast.textContent.includes("再計算の対象となる求人がありません")
    || elements.get("candidate-deepdive-header").innerHTML !== "" || recalcBadge.textContent.includes("✔")) {
  throw new Error("An empty job list must clear the old candidate view and must not report a completed calculation");
}
jobSearchResult = "unavailable";
await recalculate();
if (!recalcToast.textContent.includes("JOBS_UNAVAILABLE") || recalcBadge.textContent.includes("✔")) {
  throw new Error("An unavailable job list must be reported as a failure, not as zero results or a completed calculation");
}
jobSearchResult = null;
await searchJobs();

// Simulate changing RBAC role (#role-select) and verify PII display changes across panes
const roleSelect = elements.get("role-select");
if (!roleSelect || !roleSelect._on_change) {
  throw new Error("role-select change handler was not registered");
}

await roleSelect._on_change({ target: { value: "ComplianceOfficer" } });
if (!elements.get("proposals-container").innerHTML.includes("ComplianceOfficer Class A+B特権開示")) {
  throw new Error("Switching role-select to ComplianceOfficer did not update proposals-container PII display");
}
if (!elements.get("candidate-deepdive-header").innerHTML.includes("マイナンバー ****-****-4821")) {
  throw new Error("Switching role-select to ComplianceOfficer did not update candidate-deepdive-header Class A PII display");
}
if (!elements.get("staff-pii-list").innerHTML.includes("ComplianceOfficer Class A+B特権開示")) {
  throw new Error("Switching role-select to ComplianceOfficer did not update staff-pii-list PII display");
}

await roleSelect._on_change({ target: { value: "FabricAnalyticsReader" } });
if (!elements.get("proposals-container").innerHTML.includes("[k≥5 統計匿名化]")) {
  throw new Error("Switching role-select to FabricAnalyticsReader did not anonymize proposals-container PII display");
}
if (!elements.get("selected-job-detail").innerHTML.includes("Rust (Lv5)")) {
  throw new Error("selected-job-detail failed to render BTreeMap required_skills");
}
if (!elements.get("proposals-container").innerHTML.includes("STF-TYO-1001")) {
  throw new Error("proposals-container failed to render candidate cards");
}
const assignmentBanner = elements.get("global-mcmf-banner").innerHTML;
if (!assignmentBanner.includes("全候補の最適性は未保証") || !assignmentBanner.includes("使用エッジ 4/8")) {
  throw new Error("The allocation banner did not distinguish pruned and eligible candidates");
}
if (!elements.get("candidate-employment-history").innerHTML.includes("平均評価 ★5.0/5")) {
  throw new Error("candidate-employment-history failed to render employment evaluations");
}

// Simulate toggling Demo Mode OFF (#demo-mode-toggle) and back ON
const demoToggle = elements.get("demo-mode-toggle");
if (!demoToggle || !demoToggle._on_change) {
  throw new Error("demo-mode-toggle change handler was not registered");
}
await demoToggle._on_change({ target: { checked: false } });
if (!sandbox.document.body.classList.contains("operator-clean-mode")) {
  throw new Error("Switching demo-mode-toggle OFF did not add operator-clean-mode class to document.body");
}
if (!elements.get("demo-mode-status-label").textContent.includes("デモ: OFF")) {
  throw new Error("Switching demo-mode-toggle OFF did not update demo-mode-status-label");
}
if (!elements.get("proposals-container").innerHTML.includes("総合一致度")) {
  throw new Error("Switching demo-mode-toggle OFF did not render clean operator score pill");
}
if (elements.get("proposals-container").innerHTML.includes("Wasm拡張:")) {
  throw new Error("Switching demo-mode-toggle OFF still showed verbose Wasm拡張 pill in candidate card");
}

await demoToggle._on_change({ target: { checked: true } });
if (sandbox.document.body.classList.contains("operator-clean-mode")) {
  throw new Error("Switching demo-mode-toggle ON did not remove operator-clean-mode class from document.body");
}
if (!elements.get("demo-mode-status-label").textContent.includes("デモ: ON")) {
  throw new Error("Switching demo-mode-toggle ON did not restore demo-mode-status-label");
}
if (!elements.get("proposals-container").innerHTML.includes("Wasm拡張:")) {
  throw new Error("Switching demo-mode-toggle ON did not restore verbose Wasm拡張 pill in candidate card");
}

// Verify Left Column (Job List) and Center Column (Candidate List) 10/20/50 Pagination Bars
const jobPagerHtml = elements.get("job-pagination-bar").innerHTML;
if (
  !jobPagerHtml.includes('value="10"') ||
  !jobPagerHtml.includes('value="20"') ||
  !jobPagerHtml.includes('value="50"')
) {
  throw new Error("job-pagination-bar is missing 10/20/50 page size options");
}
const candPagerHtml = elements.get("candidate-pagination-bar").innerHTML;
if (
  !candPagerHtml.includes('value="10"') ||
  !candPagerHtml.includes('value="20"') ||
  !candPagerHtml.includes('value="50"')
) {
  throw new Error("candidate-pagination-bar is missing 10/20/50 page size options");
}

const jobSizeSelect = elements.get("job-page-size-select");
if (!jobSizeSelect || !jobSizeSelect._on_change) {
  throw new Error("job-page-size-select change handler was not registered");
}
jobSizeSelect._on_change({ target: { value: "10" } });
if (!elements.get("status-toast").textContent.includes("10件/ページ")) {
  throw new Error("Changing job-page-size-select to 10 did not update page size");
}
jobSizeSelect._on_change({ target: { value: "50" } });
if (!elements.get("status-toast").textContent.includes("50件/ページ")) {
  throw new Error("Changing job-page-size-select to 50 did not update page size");
}

const candSizeSelect = elements.get("candidate-page-size-select");
if (!candSizeSelect || !candSizeSelect._on_change) {
  throw new Error("candidate-page-size-select change handler was not registered");
}
candSizeSelect._on_change({ target: { value: "10" } });
if (!elements.get("status-toast").textContent.includes("10件/ページ")) {
  throw new Error("Changing candidate-page-size-select to 10 did not update candidate page size");
}
candSizeSelect._on_change({ target: { value: "50" } });
if (!elements.get("status-toast").textContent.includes("50件/ページ")) {
  throw new Error("Changing candidate-page-size-select to 50 did not update candidate page size");
}

// Verify Center Column Candidate Card Selection Switching (stf-1001 -> stf-1002) in Demo: OFF operator mode
await roleSelect._on_change({ target: { value: "Operator" } });
await demoToggle._on_change({ target: { checked: false } });
const initialCards = elements.get("proposals-container")._mockCards;
if (initialCards.length < 2) {
  throw new Error(`Expected >=2 proposal cards in proposals-container, found ${initialCards.length}`);
}
if (!initialCards[0].classList.contains("selected-candidate") || initialCards[1].classList.contains("selected-candidate")) {
  throw new Error("Expected first candidate card (stf-1001) to be initially selected");
}
await initialCards[1]._on_click({
  target: { closest: () => null },
});
const updatedCards = elements.get("proposals-container")._mockCards;
if (updatedCards[0].classList.contains("selected-candidate") || !updatedCards[1].classList.contains("selected-candidate")) {
  throw new Error("Clicking 2nd candidate card (stf-1002) did not move .selected-candidate class from card 1 to card 2");
}
if (updatedCards[1].getAttribute("aria-selected") !== "true" || updatedCards[0].getAttribute("aria-selected") !== "false") {
  throw new Error("Clicking 2nd candidate card did not update aria-selected attributes");
}
if (!elements.get("selected-candidate-badge").textContent.includes("STF-TYO-1002")) {
  throw new Error(`Expected selected-candidate-badge to update to STF-TYO-1002, got: ${elements.get("selected-candidate-badge").textContent}`);
}
if (!elements.get("candidate-deepdive-header").innerHTML.includes("STF-TYO-1002")) {
  throw new Error("Clicking 2nd candidate card did not update right-pane candidate-deepdive-header to STF-TYO-1002");
}

// Verify Natural-Language Feedback Input & Submission on Candidate Card
const firstNote = "Rustのスキルは十分だが通勤時間が長いため要調整";
updatedCards[1].noteInput.value = firstNote;
updatedCards[1].noteInput._on_input({ currentTarget: updatedCards[1].noteInput });
const modifyBtn = updatedCards[1].fbBtns.find((b) => b.getAttribute("data-verdict") === "MODIFY");
for (const failure of ["HTTP", "network"]) {
  rejectFeedback = failure === "HTTP";
  failFeedbackNetwork = failure === "network";
  await modifyBtn._on_click({ currentTarget: modifyBtn });
  const expectedToast = rejectFeedback ? "所見を保存できませんでした" : "所見の保存を確認できませんでした";
  if (!elements.get("status-toast").textContent.includes(expectedToast)
      || updatedCards[1].noteInput.value !== firstNote
      || updatedCards[1].fbBtns.some((b) => b.disabled)
      || mockFeedbackHistory.length !== 0) {
    throw new Error(`${failure} feedback failure must preserve the draft, allow retry, and not show success`);
  }
}
rejectFeedback = false;
failFeedbackNetwork = false;

let releaseFeedback;
feedbackResponseGate = new Promise((resolve) => { releaseFeedback = resolve; });
const postsBeforeSave = feedbackPostCount;
const save = modifyBtn._on_click({ currentTarget: modifyBtn });
const disabledOnSubmit = updatedCards[1].fbBtns.every((b) => b.disabled)
  && updatedCards[0].fbBtns.every((b) => !b.disabled);
const doubleClick = modifyBtn._on_click({ currentTarget: modifyBtn });
await updatedCards[1]._on_click({ target: { closest: () => null } });
const pendingCard = elements.get("proposals-container")._mockCards[1];
const disabledAfterRender = pendingCard.fbBtns.every((b) => b.disabled);
const pendingNote = "次の所見：条件を再確認する";
pendingCard.noteInput.value = pendingNote;
pendingCard.noteInput._on_input({ currentTarget: pendingCard.noteInput });
pendingCard.reasonSelect.value = "TARIFF_GAP";
pendingCard.reasonSelect._on_change({ currentTarget: pendingCard.reasonSelect });
const otherVerdict = pendingCard.fbBtns.find((b) => b.getAttribute("data-verdict") === "ACCEPT");
const repeat = otherVerdict._on_click({ currentTarget: otherVerdict });
releaseFeedback();
await Promise.all([save, doubleClick, repeat]);
feedbackResponseGate = null;

const savedCard = elements.get("proposals-container")._mockCards[1];
const pendingErrors = [];
if (feedbackPostCount !== postsBeforeSave + 1 || mockFeedbackHistory.length !== 1) {
  pendingErrors.push("saving feedback must prevent duplicate POSTs even after a card redraw");
}
if (!disabledOnSubmit || !disabledAfterRender || savedCard.fbBtns.some((b) => b.disabled)) {
  pendingErrors.push("verdict buttons must be disabled only while this card is saving");
}
if (savedCard.noteInput.value !== pendingNote || savedCard.reasonSelect.value !== "TARIFF_GAP") {
  pendingErrors.push("saving older feedback must not clear edits made while it was pending");
}
if (pendingErrors.length) throw new Error(pendingErrors.join("; "));

if (!lastPostedFeedbackBody || lastPostedFeedbackBody.staff_id !== "stf-1002") {
  throw new Error("Submitting feedback on 2nd candidate card did not send staff_id=stf-1002");
}
if (lastPostedFeedbackBody.note !== firstNote) {
  throw new Error(`Expected natural-language note in POST /api/v1/matching/feedback, got: ${JSON.stringify(lastPostedFeedbackBody)}`);
}
if (lastPostedFeedbackBody.reason_code !== "NATURAL_LANGUAGE_AUTO") {
  throw new Error(`Expected default reason_code NATURAL_LANGUAGE_AUTO, got: ${lastPostedFeedbackBody.reason_code}`);
}
if (!elements.get("proposals-container").innerHTML.includes(firstNote)) {
  throw new Error("proposals-container did not render recorded natural-language feedback comment");
}
if (!elements.get("proposals-container").innerHTML.includes("通勤負荷 (-評価)")) {
  throw new Error("proposals-container did not render extracted NLP axis tags");
}
if (!elements.get("status-toast").textContent.includes("フィードバック反映完了")) {
  throw new Error("A confirmed save and successful candidate refresh must report success");
}
const submitNext = savedCard.fbBtns.find((b) => b.getAttribute("data-verdict") === "MODIFY");
rejectCandidateRefresh = true;
await submitNext._on_click({ currentTarget: submitNext });
rejectCandidateRefresh = false;
const resetCard = elements.get("proposals-container")._mockCards[1];
if (lastPostedFeedbackBody.note !== pendingNote || lastPostedFeedbackBody.reason_code !== "TARIFF_GAP"
    || resetCard?.noteInput.value !== "" || resetCard.reasonSelect.value !== "NATURAL_LANGUAGE_AUTO"
    || resetCard.fbBtns.some((b) => b.disabled)
    || !elements.get("status-toast").textContent.includes("所見は保存しましたが、再採点結果を表示できませんでした")) {
  throw new Error("A refresh failure must report that feedback was saved, clear the unchanged draft, and keep the card usable");
}

resetCard.noteInput.value = "オペレーターAの所見";
resetCard.noteInput._on_input({ currentTarget: resetCard.noteInput });
feedbackResponseGate = new Promise((resolve) => { releaseFeedback = resolve; });
const operatorABtn = resetCard.fbBtns.find((b) => b.getAttribute("data-verdict") === "MODIFY");
const saveAsOperatorA = operatorABtn._on_click({ currentTarget: operatorABtn });
await elements.get("operator-select")._on_change({ target: { value: "op-b" } });
const otherOperatorCard = elements.get("proposals-container")._mockCards[1];
if (otherOperatorCard.noteInput.value !== "" || otherOperatorCard.fbBtns.some((b) => b.disabled)) {
  throw new Error("Changing operator must not carry over the previous operator's draft or pending state");
}
const readsAfterOperatorChange = candidateRequestCount;
releaseFeedback();
await saveAsOperatorA;
feedbackResponseGate = null;
if (candidateRequestCount !== readsAfterOperatorChange
    || !elements.get("status-toast").textContent.includes("オペレーター切替: op-b")) {
  throw new Error("A feedback response must not refresh candidates or replace the notification for another operator");
}

const switchTenant = (value) => elements.get("tenant-select")._on_change({ target: { value } });
const auditList = elements.get("audit-chain-list");
let releaseAudit;
let startAudit;
const auditStarted = new Promise((resolve) => { startAudit = resolve; });
auditResponseGate = {
  tenantId: secondTenant,
  started: startAudit,
  promise: new Promise((resolve) => { releaseAudit = resolve; }),
};
const slowSwitch = switchTenant(secondTenant);
const clearedDuringSwitch = auditList.innerHTML === "";
await auditStarted;
await switchTenant(firstTenant);
releaseAudit();
await slowSwitch;
auditResponseGate = null;
if (!clearedDuringSwitch || !auditList.innerHTML.includes("audit-staff-first")
    || auditList.innerHTML.includes("audit-staff-second")) {
  throw new Error("Switching tenants must clear the old audit list and ignore responses for the previous tenant");
}

await switchTenant(secondTenant);
if (!auditList.innerHTML.includes("audit-staff-second") || auditList.innerHTML.includes("audit-staff-first")) {
  throw new Error("The audit list must render the selected tenant's records after a successful refresh");
}

rejectAudit = true;
await switchTenant(firstTenant);
if (auditList.innerHTML !== ""
    || elements.get("audit-integrity-badge").textContent !== "監査記録を取得できませんでした") {
  throw new Error("An unavailable audit list must clear stale records without claiming tampering");
}
rejectAudit = false;

const switchRole = (value) => elements.get("role-select")._on_change({ target: { value } });
const scopedPiiPanels = ["candidate-deepdive-header", "staff-pii-list", "proposals-container"];
const showsPrivilegedPii = (id) => elements.get(id).innerHTML.includes("Class A+B特権開示");
const delayViewResponses = (matches) => {
  let release;
  const gate = {
    requests: [],
    matches(url, headers) {
      if (!matches(url, headers)) return false;
      this.requests.push(url);
      return true;
    },
    promise: new Promise((resolve) => { release = resolve; }),
  };
  operatorViewResponseGate = gate;
  return {
    requests: gate.requests,
    release() {
      if (operatorViewResponseGate === gate) operatorViewResponseGate = null;
      release();
    },
  };
};

let didDelayRecalculation = false;
const olderCalculation = delayViewResponses((url) => {
  if (!url.includes("/candidates") || didDelayRecalculation) return false;
  didDelayRecalculation = true;
  return true;
});
const waitingForCalculation = recalculate();
candidateElapsedMs = 0.31;
await elements.get("toggle-show-ineligible")._on_change();
const newerCalculationBadge = recalcBadge.textContent;
const newerCalculationToast = recalcToast.textContent;
candidateElapsedMs = 9.9;
olderCalculation.release();
await waitingForCalculation;
candidateElapsedMs = 0.42;
if (olderCalculation.requests.length !== 1 || !newerCalculationBadge.includes("0.31 ms")
    || recalcBadge.textContent !== newerCalculationBadge || recalcToast.textContent !== newerCalculationToast
    || refreshBtn.disabled) {
  throw new Error("An older calculation for the same job must not overwrite the latest result or claim completion");
}

const operatorSelect = elements.get("operator-select");
const delayedDirectory = delayViewResponses(
  (url, headers) => url === "/api/v1/operators" && headers["x-tenant-id"] === secondTenant
);
const waitingForOperators = switchTenant(secondTenant);
if (!operatorSelect.disabled || operatorSelect.innerHTML.includes("op-a")) {
  throw new Error("The operator selector must clear and disable before the new tenant's directory arrives");
}
await switchTenant(firstTenant);
delayedDirectory.release();
await waitingForOperators;
if (delayedDirectory.requests.length !== 1 || operatorSelect.disabled
    || !operatorSelect.innerHTML.includes("op-a") || operatorSelect.innerHTML.includes("op-med-1")) {
  throw new Error("A late operator directory must not overwrite the current tenant's choices");
}

await switchTenant(secondTenant);
if (operatorSelect.disabled || !operatorSelect.innerHTML.includes("op-med-1")
    || operatorSelect.innerHTML.includes("op-a") || lastCandidateOperator !== "op-med-1") {
  throw new Error("Candidate requests must use the operator selected from the current tenant's directory");
}
secondTenantDirectory = "empty";
await switchTenant(secondTenant);
if (!operatorSelect.disabled || lastCandidateOperator !== "demo-default"
    || !operatorSelect.innerHTML.includes("担当オペレーター未選択")) {
  throw new Error("An empty operator directory must not fall back to another tenant's operator");
}
secondTenantDirectory = "foreign";
const readsBeforeInvalidDirectory = candidateRequestCount;
await switchTenant(secondTenant);
if (!operatorSelect.disabled || candidateRequestCount !== readsBeforeInvalidDirectory
    || !elements.get("status-toast").textContent.includes("オペレーター一覧を取得できませんでした")) {
  throw new Error("A directory containing foreign operators must not populate the selector or start matching");
}
secondTenantDirectory = "scoped";
await switchTenant(firstTenant);

await switchRole("ComplianceOfficer");
if (!scopedPiiPanels.every(showsPrivilegedPii)) {
  throw new Error("The scoped-panel reset check needs a rendered privileged projection");
}
const regularView = delayViewResponses(
  (url, headers) => headers["x-operator-role"] === "Operator" && url.includes("/candidates")
);
const loadingOperatorView = switchRole("Operator");
const clearedImmediately = scopedPiiPanels.every((id) => elements.get(id).innerHTML === "");
regularView.release();
await loadingOperatorView;
const privilegedView = delayViewResponses(
  (url, headers) => headers["x-operator-role"] === "ComplianceOfficer"
    && (url.includes("/candidates") || url.startsWith("/api/v1/staff?"))
);
const oldPrivilegedView = switchRole("ComplianceOfficer");
await switchRole("Operator");
const currentRoleToast = elements.get("status-toast").textContent;
privilegedView.release();
await oldPrivilegedView;
if (!clearedImmediately || privilegedView.requests.length !== 2 || scopedPiiPanels.some(showsPrivilegedPii)
    || !currentRoleToast.includes("[Operator]")
    || elements.get("status-toast").textContent !== currentRoleToast) {
  throw new Error("Role changes must clear privileged projections immediately and reject late renders and notifications");
}

await switchRole("ComplianceOfficer");
const detailResponse = delayViewResponses(
  (url, headers) => headers["x-operator-role"] === "ComplianceOfficer" && url.startsWith("/api/v1/staff/")
);
const oldCard = elements.get("proposals-container")._mockCards[0];
const oldDetail = oldCard._on_click({ target: { closest: () => null } });
const nextCandidates = delayViewResponses(
  (url, headers) => headers["x-operator-role"] === "Operator" && url.includes("/candidates")
);
const nextRole = switchRole("Operator");
detailResponse.release();
await oldDetail;
const detailStayedClear = elements.get("candidate-deepdive-header").innerHTML === "";
nextCandidates.release();
await nextRole;
if (detailResponse.requests.length !== 1 || !detailStayedClear || showsPrivilegedPii("candidate-deepdive-header")) {
  throw new Error("A detail request already in flight must not redraw after switching roles");
}

let heldCopilotExample = false;
const olderCopilotMode = delayViewResponses((url) => {
  if (url !== "/api/v1/copilot/assist" || heldCopilotExample) return false;
  heldCopilotExample = true;
  return true;
});
const oldMode = reloadCopilotExample();
await copilotButtons[2]._on_click();
olderCopilotMode.release();
await oldMode;
if (olderCopilotMode.requests.length !== 1 || !copilotResult.innerHTML.includes("業務支援の例 (scout_draft)")) {
  throw new Error("A late Copilot example must not replace the newly selected mode");
}

const copilotResponse = delayViewResponses((url) => url === "/api/v1/copilot/assist");
const oldCopilot = reloadCopilotExample();
await elements.get("operator-select")._on_change({ target: { value: "op-b" } });
copilotResponse.release();
await oldCopilot;
if (copilotResponse.requests.length !== 1 || copilotResult.innerHTML !== "") {
  throw new Error("An operator change must clear the panel and ignore its previous example request");
}

const revealPanels = [
  ["candidate-deepdive-header", "deepdive-pii-audit-msg"],
  ["staff-pii-list", "pii-box-stf-1001"],
];
const clickReveal = (panelId) => {
  const reveal = elements.get(panelId)._revealButton;
  return reveal._on_click({ currentTarget: reveal });
};
revealResponseGate = Promise.resolve();
for (const [panelId, messageId] of revealPanels) {
  await clickReveal(panelId);
  if (!elements.get(messageId).textContent.includes("synthetic-reveal-result")) {
    throw new Error(`${panelId} must still display a successful reveal in the active view`);
  }
}
let releaseReveal;
revealResponseGate = new Promise((resolve) => { releaseReveal = resolve; });
const revealsBeforeSwitch = revealPostCount;
const oldReveals = revealPanels.map(([panelId]) => clickReveal(panelId));
const secondView = switchTenant(secondTenant);
const previousOutputsRemoved = revealPanels.every(([, id]) => !elements.has(id));
await secondView;
await switchTenant(firstTenant);
const currentTenantToast = elements.get("status-toast").textContent;
releaseReveal();
await Promise.all(oldReveals);
revealResponseGate = null;
if (!previousOutputsRemoved || revealPostCount !== revealsBeforeSwitch + 2
    || revealPanels.some(([, id]) => elements.get(id).textContent.includes("synthetic-reveal-result"))
    || elements.get("status-toast").textContent !== currentTenantToast) {
  throw new Error("Pending PII reveals must not return to the view after switching away and back");
}

for (const [panelId, messageId] of revealPanels) {
  await clickReveal(panelId);
  const message = elements.get(messageId).textContent;
  if (!message.includes("DENY_VELOCITY_LIMIT") || !message.includes("デモ監査 #9") || message.includes("Sentinel")) {
    throw new Error(`${panelId} must display only the recorded local audit result for a denied reveal`);
  }
  failRevealNetwork = true;
  await clickReveal(panelId);
  failRevealNetwork = false;
  if (!elements.get(messageId).textContent.includes("開示結果を確認できませんでした")
      || elements.get("status-toast").textContent.includes("開示成功")) {
    throw new Error(`${panelId} must report an uncertain reveal result after a connection failure`);
  }
}
if (!elements.get("saas-metrics-summary").innerHTML.includes("デモの開示拒否（起動後累計）: 7")) {
  throw new Error("The control panel must identify the local denial count as a demo-process total");
}

const submitEvidence = () => elements.get("add-evidence-form")._on_submit({ preventDefault() {} });
const evidenceNote = elements.get("evidence-note-input");
const evidenceList = elements.get("candidate-evidence-list");
const statusToast = elements.get("status-toast");
elements.get("evidence-kind-select").value = "work_fact";
elements.get("evidence-source-select").value = "authorized_reference";
evidenceNote.value = "  エビデンス追記テスト  ";
const originalEvidence = evidenceList.innerHTML;
if (!originalEvidence.includes("確認済み（デモ例）")) {
  throw new Error("Existing verified evidence must be identified as a fixture, not as verification performed by the demo");
}
for (const [failure, expectedMessage] of [
  ["refused", "STAFF_NOT_FOUND"],
  ["network", "保存を確認できませんでした"],
  ["invalid receipt", "保存を確認できませんでした"],
  ["verified receipt", "保存を確認できませんでした"],
]) {
  evidenceFailure = failure;
  await submitEvidence();
  if (evidenceNote.value !== "  エビデンス追記テスト  " || evidenceList.innerHTML !== originalEvidence
      || !statusToast.textContent.includes(expectedMessage) || statusToast.textContent.includes("追記しました")) {
    throw new Error(`${failure}: evidence without a confirmed save must keep the original input and report the failure`);
  }
}
evidenceFailure = null;
await submitEvidence();
if (evidenceNote.value !== "" || !statusToast.textContent.includes("未確認として追記しました")
    || !evidenceList.innerHTML.includes("エビデンス追記テスト") || lastEvidencePost.staffId !== "stf-1001"
    || !evidenceList.innerHTML.includes("未確認") || !evidenceList.innerHTML.includes("観察日: 未指定")
    || lastEvidencePost.note !== "エビデンス追記テスト" || lastEvidencePost.source !== "authorized_reference"
    || Object.hasOwn(lastEvidencePost, "verification")) {
  throw new Error("Only a confirmed unverified receipt may update the targeted staff's list and clear the draft");
}

evidenceNote.value = "職務範囲 <追加分>";
let releaseEvidence;
evidenceResponseGate = new Promise((resolve) => { releaseEvidence = resolve; });
const countBeforePendingSave = evidencePostCount;
const savingEvidence = submitEvidence();
evidenceNote.value = "次の追記メモ";
const duplicateSave = submitEvidence();
const olderProfileResponse = delayViewResponses((url) => url === "/api/v1/staff/stf-1001");
const selectedCard = elements.get("proposals-container")._mockCards[0];
const olderProfile = selectedCard._on_click({ target: { closest: () => null } });
releaseEvidence();
await Promise.all([savingEvidence, duplicateSave]);
olderProfileResponse.release();
await olderProfile;
if (evidencePostCount !== countBeforePendingSave + 1 || evidenceNote.value !== "次の追記メモ"
    || olderProfileResponse.requests.length !== 1 || !evidenceList.innerHTML.includes("職務範囲 &lt;追加分&gt;")) {
  throw new Error("A pending evidence save must preserve newer input, deduplicate submits, and outlast an older detail read");
}

evidenceResponseGate = new Promise((resolve) => { releaseEvidence = resolve; });
const oldEvidenceSave = submitEvidence();
await switchTenant(secondTenant);
evidenceNote.value = "新しいテナントのメモ";
const newScopeToast = statusToast.textContent;
const newScopeEvidence = evidenceList.innerHTML;
releaseEvidence();
await oldEvidenceSave;
evidenceResponseGate = null;
if (evidenceNote.value !== "新しいテナントのメモ" || statusToast.textContent !== newScopeToast
    || evidenceList.innerHTML !== newScopeEvidence) {
  throw new Error("A late evidence receipt must not change another tenant's form, status, or evidence list");
}

const introductionsPanel = elements.get("introductions-list");
const introductionButton = (action) => introductionsPanel.querySelectorAll(".btn-intro-action")
  .find((btn) => btn.getAttribute("data-action") === action);
const clickIntroduction = (action) => {
  const btn = introductionButton(action);
  if (!btn) throw new Error(`Missing introduction action: ${action}`);
  return btn._on_click({ currentTarget: btn });
};
if (introductionButton("confirm_placement") || introductionButton("record_consent")) {
  throw new Error("The shortlist must not expose consent recording or placement before a consent request");
}
await clickIntroduction("propose_interview");
if (!statusToast.textContent.includes("事前面談の制限: 紹介予定派遣のみです")) {
  throw new Error("The standard dispatch restriction must report the specific prior interview denial");
}
for (const [failure, expectedMessage] of [
  ["network", "更新を確認できませんでした"],
  ["http", "更新を確認できませんでした"],
  ["conflict", "INTRODUCTION_TRANSITION_CONFLICT"],
]) {
  introductionFailure = failure;
  await clickIntroduction("request_consent");
  if (!statusToast.textContent.includes(expectedMessage) || statusToast.textContent.includes("事前面談の制限")
      || !introductionButton("request_consent") || introductionButton("confirm_placement")) {
    throw new Error(`${failure} must not report a legal restriction or advance the shortlist`);
  }
}
introductionFailure = null;
await clickIntroduction("request_consent");
if (introductionButton("confirm_placement")) {
  throw new Error("A consent request alone must not expose placement confirmation");
}
await clickIntroduction("record_consent");
await clickIntroduction("confirm_placement");
if (!statusToast.textContent.includes("就業決定を記録済（デモ）")
    || !introductionsPanel.innerHTML.includes("就業決定を記録済（デモ）")
    || /明示書発行済|btn-intro-action/.test(introductionsPanel.innerHTML)) {
  throw new Error("Placement confirmation must render an inert demo record, not claim document issuance");
}

const createIntro = () => elements.get("btn-create-intro")._on_click();
const introNote = elements.get("intro-note-input");
introNote.value = "候補選定のコメント";
for (const [outcome, expectedMessage] of [
  ["ineligible", "現在の派遣条件を満たしていません"],
  ["existing", "入力したコメントは保存していません"],
  ["network", "候補選定の登録を確認できませんでした"],
]) {
  introductionCreateOutcome = outcome;
  await createIntro();
  if (introNote.value !== "候補選定のコメント" || !statusToast.textContent.includes(expectedMessage)
      || statusToast.textContent.includes("候補選定に登録しました")) {
    throw new Error(`Introduction creation must not clear input or report a new save on ${outcome}`);
  }
}
introductionCreateOutcome = "created";
await createIntro();
if (introNote.value !== "" || !statusToast.textContent.includes("候補選定に登録しました")
    || !introductionsPanel.innerHTML.includes("候補選定のコメント")) {
  throw new Error("A confirmed new introduction must display its saved note and clear the draft");
}

await switchRole("SecurityAdmin");
const tenantSlug = elements.get("new-tenant-slug");
const tenantName = elements.get("new-tenant-name");
const stackOutput = elements.get("tenant-stack-output");
tenantSlug.value = "demo-registry-east";
tenantName.value = "地域 <人材>";
elements.get("new-tenant-mode").value = "SharedPoolRls";
const registerTenant = () => elements.get("create-tenant-form")._on_submit({ preventDefault() {} });
for (const [result, message] of [
  ["duplicate", "DEMO_TENANT_SLUG_EXISTS"],
  ["network", "登録を確認できませんでした"],
  ["legacy", "登録を確認できませんでした"],
]) {
  tenantRegistrationResult = result;
  await registerTenant();
  if (stackOutput.textContent !== "" || !statusToast.textContent.includes(message)
      || tenantSlug.value !== "demo-registry-east" || tenantName.value !== "地域 <人材>") {
    throw new Error(`Tenant registration must preserve the draft and not display a plan on ${result}`);
  }
}
tenantRegistrationResult = null;
await registerTenant();
if (!stackOutput.textContent.includes("テンプレート参照（未実行）: infra/stacks/tenant-shared-rls.bicep")
    || !statusToast.textContent.includes("Azure は操作していません")
    || !tenantsTable.innerHTML.includes("デモ登録のみ・Azure 未操作")
    || !tenantsTable.innerHTML.includes("地域 &lt;人材&gt;")
    || !elements.get("tenant-select").innerHTML.includes("地域 &lt;人材&gt;")) {
  throw new Error("Registration must confirm only a demo record and render the template reference and escaped label");
}

console.log("[OK] Web Portal UI Contract, Candidate Card Selection, Natural-Language Feedback, Demo Mode ON/OFF Toggle, 10/20/50 Pagination, Responsive Breakpoints, BFF bindings, and DOM runtime execution verified.");

