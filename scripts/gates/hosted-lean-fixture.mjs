export const repository = "example/framework";
export const commit = "1".repeat(40);
const otherCommit = "2".repeat(40);
const base = `repos/${repository}`;
const workflow = `${base}/actions/workflows/quality.yml`;
const workflowPath = ".github/workflows/quality.yml";
const leanCheck = "Release gate: Lean proof and implementation coverage";
const passed = { status: "completed", conclusion: "success" };
const branchRules = `${base}/rules/branches/main?per_page=100`;
const ruleset = `${base}/rulesets/73?includes_parents=false`;

export function hostedLeanFixture({
  main_matches = true, active_strict_rule = true, bypass_absent = true, workflow_active = true,
  exact_run_scope = true, workflow_passed = true, job_passed = true, proof_steps_passed = true,
  check_run_matches = true, main_stable = true, active_rule_stable = true, bypass_absent_stable = true,
} = {}, candidate = commit) {
  const requiredRule = {
    type: "required_status_checks",
    parameters: {
      strict_required_status_checks_policy: active_strict_rule,
      required_status_checks: [{ context: leanCheck, integration_id: 42 }],
    },
  };
  const routes = {
    [`${base}/branches/main`]: { name: "main", commit: { sha: main_matches ? candidate : otherCommit } },
    [branchRules]: [[], [{ ...requiredRule, ruleset_source_type: "Repository", ruleset_source: repository, ruleset_id: 73 }]],
    "apps/github-actions": { slug: "github-actions", id: 42 },
    [ruleset]: {
      id: 73, source: repository, source_type: "Repository", target: "branch", enforcement: "active",
      bypass_actors: bypass_absent ? [] : [{ actor_type: "RepositoryRole" }], rules: [structuredClone(requiredRule)],
    },
    [workflow]: { id: 38, path: workflowPath, state: workflow_active ? "active" : "disabled_manually" },
    [`${workflow}/runs?branch=main&event=push&head_sha=${candidate}&per_page=100`]: [{ workflow_runs: [{
      id: 19, run_attempt: 2, check_suite_id: 65, created_at: "2026-01-01T00:00:00Z", workflow_id: 38, path: workflowPath,
      head_branch: "main", head_sha: exact_run_scope ? candidate : otherCommit, event: "push",
      repository: { full_name: repository }, head_repository: { full_name: repository },
      ...passed, conclusion: workflow_passed ? "success" : "failure",
    }] }],
    [`${base}/actions/runs/19/attempts/2/jobs?per_page=100`]: [{ jobs: [{
      name: leanCheck, run_id: 19, run_attempt: 2, head_sha: candidate,
      check_run_url: `https://api.github.com/${base}/check-runs/77`,
      ...passed, conclusion: job_passed ? "success" : "skipped",
      steps: [
        { name: "Require proof audit and implementation evidence on this revision", ...passed },
        { name: "Require full Lean-eligible proof and implementation coverage", ...passed,
          conclusion: proof_steps_passed ? "success" : "skipped" },
      ],
    }] }],
    [`${base}/check-runs/77`]: {
      id: 77, name: leanCheck, head_sha: candidate, check_suite: { id: 65 },
      app: { id: check_run_matches ? 42 : 43, slug: "github-actions" }, ...passed,
    },
  };
  let mainReads = 0, ruleReads = 0, detailReads = 0;
  return {
    routes,
    api(endpoint, paginate = false) {
      if (!Object.hasOwn(routes, endpoint) || paginate !== Array.isArray(routes[endpoint])) {
        throw new Error(`Unexpected test API call to ${endpoint}`);
      }
      if (endpoint === `${base}/branches/main` && ++mainReads > 1 && !main_stable) {
        return { name: "main", commit: { sha: otherCommit } };
      }
      if (endpoint === branchRules && ++ruleReads > 1 && !active_rule_stable) {
        return [[]];
      }
      if (endpoint === ruleset && ++detailReads > 1 && !bypass_absent_stable) {
        return { ...structuredClone(routes[endpoint]), bypass_actors: [{ actor_type: "RepositoryRole" }] };
      }
      return structuredClone(routes[endpoint]);
    },
  };
}
