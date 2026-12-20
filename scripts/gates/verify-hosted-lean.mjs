import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";

const branchName = "main";
const workflowFile = "quality.yml";
const workflowPath = `.github/workflows/${workflowFile}`;
const leanCheck = "Release gate: Lean proof and implementation coverage";
const leanSteps = [
  "Require proof audit and implementation evidence on this revision",
  "Require full Lean-eligible proof and implementation coverage",
];

function check(condition, message) {
  if (!condition) throw new Error(message);
}

function readGitHub(endpoint, paginate = false) {
  const result = spawnSync("gh", ["api", "--method", "GET", "--hostname", "github.com",
    "-H", "Accept: application/vnd.github+json", "-H", "X-GitHub-Api-Version: 2022-11-28",
    ...(paginate ? ["--paginate", "--slurp"] : []), endpoint],
  { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], timeout: 30_000, maxBuffer: 16 * 1024 ** 2 });
  const reason = result.error?.code ?? /HTTP (\d{3})/.exec(result.stderr ?? "")?.[0];
  check(result.status === 0, `Cannot read GitHub ${endpoint}${reason ? ` (${reason})` : ""}`);
  try {
    return JSON.parse(result.stdout);
  } catch {
    throw new Error(`Invalid GitHub JSON for ${endpoint}`);
  }
}

function sameRepo(actual, expected) {
  return typeof actual === "string" && actual.toLowerCase() === expected.toLowerCase();
}

function validRepo(repository) {
  return typeof repository === "string" && /^[a-z0-9][a-z0-9-]*\/[a-z0-9_.-]+$/i.test(repository) &&
    !repository.endsWith("/.") && !repository.endsWith("/..");
}

function positiveId(value) {
  return Number.isSafeInteger(value) && value > 0;
}

function actionsAppId(api) {
  const app = api("apps/github-actions");
  check(app?.slug === "github-actions" && positiveId(app.id), "Cannot identify the GitHub Actions integration");
  return app.id;
}

function collectPages(pages, key, label) {
  const items = Array.isArray(pages) && pages.length > 0 && pages.map((page) => key ? page?.[key] : page);
  check(items && items.every(Array.isArray), `Invalid GitHub ${label} listing`);
  return items.flat();
}

function requiredLean(rule, appId) {
  const params = rule?.parameters;
  return rule?.type === "required_status_checks" &&
    params?.strict_required_status_checks_policy === true &&
    Array.isArray(params.required_status_checks) &&
    params.required_status_checks.some((status) => status?.context === leanCheck && status.integration_id === appId);
}

function requireEnforcement(api, base, repository, expected) {
  const rules = collectPages(api(`${base}/rules/branches/${branchName}?per_page=100`, true), null, "branch rule");
  check(rules.length > 0, `GitHub ${repository}/${branchName} has no active branch rules`);
  const appId = expected?.appId ?? actionsAppId(api);
  const candidates = rules.filter((rule) => requiredLean(rule, appId) &&
    rule.ruleset_source_type === "Repository" && sameRepo(rule.ruleset_source, repository) &&
    positiveId(rule.ruleset_id) && (!expected || rule.ruleset_id === expected.rulesetId));
  check(candidates.length > 0, `No active strict repository rule requires '${leanCheck}' from GitHub Actions on ${branchName}`);
  for (const { ruleset_id: id } of candidates) {
    const detail = api(`${base}/rulesets/${id}?includes_parents=false`);
    if (detail?.id === id && detail.source_type === "Repository" && sameRepo(detail.source, repository) &&
        detail.target === "branch" && detail.enforcement === "active" &&
        Array.isArray(detail.bypass_actors) && detail.bypass_actors.length === 0 &&
        Array.isArray(detail.rules) && detail.rules.some((rule) => requiredLean(rule, appId))) {
      return { rulesetId: id, appId };
    }
  }
  throw new Error("No enforcing Lean ruleset has a visible empty bypass list; check repository permissions and bypass actors");
}

function requireWorkflowSuccess(api, base, repository, commit, appId) {
  const workflow = api(`${base}/actions/workflows/${workflowFile}`);
  check(workflow?.path === workflowPath && workflow.state === "active" && positiveId(workflow.id),
    `Required workflow ${workflowPath} is not active`);
  const runs = collectPages(api(`${base}/actions/workflows/${workflowFile}/runs?` +
    `branch=${branchName}&event=push&head_sha=${commit}&per_page=100`, true), "workflow_runs", "workflow run");
  check(runs.length > 0, `No push run of ${workflowPath} on ${branchName} for candidate ${commit}`);
  check(runs.every((run) => positiveId(run?.id) && positiveId(run.run_attempt) && positiveId(run.check_suite_id) &&
    typeof run.created_at === "string" &&
    Number.isFinite(Date.parse(run.created_at)) && run.workflow_id === workflow.id && run.path === workflowPath &&
    run.head_sha === commit && run.event === "push" && run.head_branch === branchName &&
    sameRepo(run.repository?.full_name, repository) && sameRepo(run.head_repository?.full_name, repository)),
  "GitHub returned a workflow run outside the exact candidate scope");
  const [run] = runs.sort((a, b) => Date.parse(b.created_at) - Date.parse(a.created_at) || b.id - a.id);
  check(run.status === "completed" && run.conclusion === "success", `Latest candidate quality workflow run ${run.id} did not succeed`);
  const jobs = collectPages(api(`${base}/actions/runs/${run.id}/attempts/${run.run_attempt}/jobs?per_page=100`, true),
    "jobs", "workflow job");
  const leanJobs = jobs.filter((job) => job?.name === leanCheck);
  check(leanJobs.length === 1, `Expected one '${leanCheck}' job in run ${run.id}, attempt ${run.run_attempt}`);
  const [job] = leanJobs;
  check(job.run_id === run.id && job.run_attempt === run.run_attempt && job.head_sha === commit &&
    job.status === "completed" && job.conclusion === "success", `Lean job did not succeed on candidate ${commit}`);
  for (const name of leanSteps) {
    const matching = Array.isArray(job.steps) ? job.steps.filter((step) => step?.name === name) : [];
    check(matching.length === 1 && matching[0].status === "completed" && matching[0].conclusion === "success",
      `Lean job is missing a successful '${name}' step`);
  }
  const checkUrl = typeof job.check_run_url === "string" &&
    /^https:\/\/api\.github\.com\/repos\/([^/?#]+\/[^/?#]+)\/check-runs\/([1-9]\d*)$/i.exec(job.check_run_url);
  check(checkUrl && sameRepo(checkUrl[1], repository) && positiveId(Number(checkUrl[2])),
    "Lean job has no valid check-run reference for this repository");
  const checkRun = api(`${base}/check-runs/${checkUrl[2]}`);
  check(checkRun?.id === Number(checkUrl[2]) && checkRun.name === leanCheck && checkRun.head_sha === commit &&
    checkRun.check_suite?.id === run.check_suite_id && checkRun.app?.id === appId && checkRun.app?.slug === "github-actions" &&
    checkRun.status === "completed" && checkRun.conclusion === "success",
  "Lean check run must succeed on the candidate and belong to the workflow's GitHub Actions check suite");
  return { runId: run.id, attempt: run.run_attempt };
}

export function verifyHostedLean(repository, commit, api = readGitHub) {
  check(validRepo(repository) && typeof commit === "string" && /^[0-9a-f]{40}$/.test(commit),
    "Usage: verify-gate.sh G0-hosted-lean OWNER/REPO FULL_COMMIT_SHA");
  const base = `repos/${repository}`;
  const readMain = () => api(`${base}/branches/${branchName}`);
  const main = readMain();
  check(main?.name === branchName && main.commit?.sha === commit, `Candidate ${commit} is not the current GitHub ${repository}/${branchName} head`);
  const enforcement = requireEnforcement(api, base, repository);
  const run = requireWorkflowSuccess(api, base, repository, commit, enforcement.appId);
  requireEnforcement(api, base, repository, enforcement);
  check(readMain()?.commit?.sha === commit, `GitHub ${repository}/${branchName} changed during verification`);
  return { rulesetId: enforcement.rulesetId, ...run };
}

export function prepareHostedLeanRuleset(repository, api = readGitHub) {
  check(validRepo(repository), "Usage: prepare-hosted-lean-ruleset.mjs OWNER/REPO");
  const metadata = api(`repos/${repository}`);
  check(sameRepo(metadata?.full_name, repository) && metadata.default_branch === branchName &&
    metadata.archived === false && metadata.disabled === false,
  `GitHub ${repository} must be an active repository with default branch ${branchName}`);
  return {
    name: "StaffMatch Lean release gate",
    target: "branch",
    enforcement: "active",
    bypass_actors: [],
    conditions: { ref_name: { include: [`refs/heads/${branchName}`], exclude: [] } },
    rules: [{
      type: "required_status_checks",
      parameters: {
        strict_required_status_checks_policy: true,
        required_status_checks: [{ context: leanCheck, integration_id: actionsAppId(api) }],
      },
    }],
  };
}

if (import.meta.main ?? (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href)) {
  try {
    const [repository, commit, ...extra] = process.argv.slice(2);
    check(extra.length === 0, "Usage: verify-gate.sh G0-hosted-lean OWNER/REPO FULL_COMMIT_SHA");
    const { rulesetId, runId, attempt } = verifyHostedLean(repository, commit);
    console.log(`[PASS] Hosted Lean: ${repository}/${branchName} ${commit}; ruleset ${rulesetId}; workflow run ${runId}, attempt ${attempt}. This does not certify G6 or authorize publication.`);
  } catch (error) {
    console.error(`[NOT VERIFIED] ${error.message}`);
    process.exitCode = 1;
  }
}
