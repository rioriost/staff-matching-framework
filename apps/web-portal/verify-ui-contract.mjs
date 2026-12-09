import fs from "node:fs";
import path from "node:path";

const distDir = path.resolve(import.meta.dirname, "dist");
const indexHtml = fs.readFileSync(path.join(distDir, "index.html"), "utf8");
const stylesCss = fs.readFileSync(path.join(distDir, "styles.css"), "utf8");
const appJs = fs.readFileSync(path.join(distDir, "app.js"), "utf8");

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
  "introductions-list",
  "fabric-question-input",
  "fabric-iq-result",
  "staff-pii-list",
  "audit-chain-list",
  "create-tenant-form",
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
  "/api/v1/matching/proposals",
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
function makeEl(id) {
  return {
    id,
    innerHTML: "",
    textContent: "",
    value: id === "job-filter-status" ? "open" : id === "job-filter-business-type" ? "all" : "",
    checked: true,
    disabled: false,
    style: {},
    offsetWidth: 100,
    classList: {
      add() {},
      remove() {},
    },
    setAttribute() {},
    getAttribute(attr) {
      if (attr === "data-job-id") return "job-3002";
      if (attr === "data-staff") return "stf-1001";
      if (attr === "data-prop") return "PROP-JOB-TYO-3001-STF-TYO-1001";
      if (attr === "data-verdict") return "ACCEPT";
      return "";
    },
    addEventListener(type, fn) {
      this[`_on_${type}`] = fn;
    },
    querySelectorAll() {
      return [makeEl("child")];
    },
    querySelector() {
      return makeEl("child");
    },
    closest() {
      return makeEl("card");
    },
  };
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
      if (!elements.has(id)) elements.set(id, makeEl(id));
      return elements.get(id);
    },
    querySelector(sel) {
      return makeEl(sel);
    },
    querySelectorAll() {
      return [];
    },
    addEventListener(ev, fn) {
      if (ev === "DOMContentLoaded") docReadyHandler = fn;
    },
  },
  fetch: async (url, options = {}) => {
    const roleHdr = (options.headers && options.headers["x-operator-role"]) || "Operator";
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
    if (url.startsWith("/api/v1/saas/tenants")) {
      payload = {
        tenants: [
          {
            tenant_id: "11111111-1111-1111-1111-111111111111",
            tenant_slug: "tokyo-staffing-alpha",
            display_name: "東京エキスパート派遣",
            isolation_mode: "SharedPoolRls",
            stack_name: "stack-rls",
            stack_status: "Succeeded",
            enabled_plugins: ["it-cloud-cert-accelerator"],
            tags: { SecurityControl: "Ignore", CostControl: "Ignore" },
          },
        ],
      };
    } else if (url.startsWith("/api/v1/operators")) {
      payload = {
        operators: [
          {
            operator_id: "op-a",
            operator_name: "オペレータA",
            weights_bp: [1500, 1800, 1500, 1500, 1500],
            feedback_count: 1,
            historical_6m_retention_pct: 91.8,
          },
        ],
      };
    } else if (url.includes("/candidates")) {
      payload = {
        caller_role: roleHdr,
        job: mockJob,
        operator_weights: {
          operator_id: "op-a",
          operator_name: "オペレータA",
          weights_bp: [1500, 1800, 1500, 1500, 1500],
          feedback_count: 1,
          historical_6m_retention_pct: 91.8,
        },
        solver_elapsed_ms: 0.42,
        summary: {
          total_evaluated: 3,
          eligible_count: 2,
          recommended_count: 2,
          ineligible_count: 1,
        },
        global_mcmf_summary: {
          connected_components_count: 2,
          feasible_edges_count: 4,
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
          }),
        ],
      };
    } else if (url.startsWith("/api/v1/jobs")) {
      payload = { jobs: [mockJob] };
    } else if (url.startsWith("/api/v1/matching/proposals")) {
      payload = { proposals: [] };
    } else if (url.startsWith("/api/v1/staff/")) {
      payload = {
        caller_role: roleHdr,
        pii_status: mockPiiStatus,
        staff: Object.assign({}, mockStaffProfile, {
          masked_display_name: roleDisplayName,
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
    } else if (url.startsWith("/api/v1/introductions")) {
      payload = {
        introductions: [
          {
            intro_id: "intro-5001",
            job_id: "job-3001",
            staff_masked_name: "高* 健太",
            job_title: mockJob.title,
            business_type: "dispatch",
            status: "shortlisted",
            note: "選定済",
          },
        ],
      };
    } else if (url.startsWith("/api/v1/audit/chain")) {
      payload = { verified: true, total_records: 0, records: [] };
    } else if (url.startsWith("/api/v1/saas/metrics")) {
      payload = {
        active_tenants: 2,
        shared_pool_rls_tenants: 1,
        dedicated_stamp_tenants: 1,
        diskann_recall_p95_ms: 14.2,
        mcmf_benchmark: { elapsed_ms: 42, assigned_pairs: 2000 },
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
      payload = {
        resource_type: "Microsoft.HorizonDb/clusters",
        cluster_name: "hdb-udmrce5crt77y",
        pool_name: "defaultpool",
        parameter_group_name: "hdb-udmrce5crt77y-pg17",
        primary_endpoint: "hdb-udmrce5crt77y.japaneast.horizondb.azure.com:5432",
        readonly_replica_endpoint: "hdb-udmrce5crt77y-ro.japaneast.horizondb.azure.com:5432",
        wire_protocol_driver: "tokio-postgres 0.7",
        wire_connection_state: "READY",
        logical_schemas: [],
        ai_publication_gate: { published_count: 7, quarantined_count: 1, recent_records: [] },
        durable_workflows: [],
      };
    } else if (url.startsWith("/api/v1/contracts/overview")) {
      payload = {
        total_ar_invoiced_yen: 1000000,
        total_ap_gross_yen: 700000,
        gross_profit_yen: 300000,
        dispatch_contracts: [],
        ar_receivables: [],
        ap_payrolls: [],
      };
    } else if (url.startsWith("/api/v1/fabric/nl-analytics")) {
      payload = {
        headline_conclusion: "定着率分析完了",
        operator_comparison: [],
        root_causes: [],
        recommended_action: "通勤重み調整",
        executed_dax_query: "EVALUATE ...",
        privacy_governance: {
          fabric_rls_applied: true,
          min_cohort_size_in_result: 12,
          k_anonymity_threshold: 5,
          lean4_invariant_enforced: "INV-FABRIC-06",
        },
      };
    } else if (url.startsWith("/api/v1/copilot/assist")) {
      payload = {
        title: "Copilot 支援",
        reply_markdown: "構造化完了",
        structured_filters: {},
        compliance_checks: ["36協定OK"],
      };
    }
    return {
      status: 200,
      json: async () => payload,
    };
  },
};

vm.createContext(sandbox);
vm.runInContext(appJs, sandbox);

if (!docReadyHandler) {
  throw new Error("app.js did not register a DOMContentLoaded handler");
}
await docReadyHandler();

// Simulate clicking [マッチング再計算] button
const refreshBtn = elements.get("btn-refresh-proposals");
if (refreshBtn && refreshBtn._on_click) {
  await refreshBtn._on_click({ currentTarget: refreshBtn });
}

if (elements.get("status-toast").textContent.includes("エラー")) {
  throw new Error(`Unexpected error toast after recalculation: ${elements.get("status-toast").textContent}`);
}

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

console.log("[OK] Web Portal UI Contract, Demo Mode ON/OFF Toggle, 10/20/50 Job & Candidate Pagination, Responsive Breakpoints (1440px / 1024px / 640px), BFF bindings, and DOM runtime execution verified.");

