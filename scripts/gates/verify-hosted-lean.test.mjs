import assert from "node:assert/strict";
import { test } from "node:test";
import { commit, hostedLeanFixture, repository } from "./hosted-lean-fixture.mjs";
import { verifyHostedLean } from "./verify-hosted-lean.mjs";

function rejects(change, message) {
  const { routes, api } = hostedLeanFixture();
  change(routes);
  assert.throws(() => verifyHostedLean(repository, commit, api), message);
}

test("matches the active strict Actions rule and both executed Lean steps on the exact main SHA", () => {
  assert.deepEqual(verifyHostedLean(repository, commit, hostedLeanFixture().api), { rulesetId: 73, runId: 19, attempt: 2 });
});

test("fails closed on missing rules, checks with unrestricted sources, or hidden bypass actors", () => {
  rejects((routes) => { routes[`repos/${repository}/rules/branches/main?per_page=100`] = [[]]; }, /no active branch rules/);
  rejects((routes) => {
    delete routes[`repos/${repository}/rules/branches/main?per_page=100`][1][0].parameters.required_status_checks[0].integration_id;
  }, /strict repository rule/);
  rejects((routes) => { delete routes[`repos/${repository}/rulesets/73?includes_parents=false`].bypass_actors; }, /visible empty bypass list/);
});

test("rejects enforcement removed or made bypassable after checking the workflow", () => {
  for (const [options, reason] of [
    [{ active_rule_stable: false }, /no active branch rules/],
    [{ bypass_absent_stable: false }, /visible empty bypass list/],
  ]) {
    assert.throws(() => verifyHostedLean(repository, commit, hostedLeanFixture(options).api), reason);
  }
});

test("rejects a cancelled newer push run and a workflow job from an earlier attempt", () => {
  const runs = `repos/${repository}/actions/workflows/quality.yml/runs?branch=main&event=push&head_sha=${commit}&per_page=100`;
  rejects((routes) => {
    const [older] = routes[runs][0].workflow_runs;
    routes[runs].push({ workflow_runs: [{ ...older, id: 20, created_at: "2026-01-02T00:00:00Z", conclusion: "cancelled" }] });
  }, /Latest candidate quality workflow run 20 did not succeed/);
  rejects((routes) => {
    routes[`repos/${repository}/actions/runs/19/attempts/2/jobs?per_page=100`][0].jobs[0].run_attempt = 1;
  }, /Lean job did not succeed/);
});

test("requires a repository and a full SHA before making a read", () => {
  const api = () => assert.fail("invalid input reached the API");
  for (const [repo, sha] of [["invalid/repo/child", commit], [repository, "abcdef0"]]) {
    assert.throws(() => verifyHostedLean(repo, sha, api), /Usage:/);
  }
});

test("rejects a same-name check run linked to another suite or another scope", () => {
  rejects((routes) => {
    routes[`repos/${repository}/check-runs/77`].check_suite.id = 64;
  }, /workflow's GitHub Actions check suite/);
  rejects((routes) => {
    routes[`repos/${repository}/actions/runs/19/attempts/2/jobs?per_page=100`][0].jobs[0].check_run_url =
      "https://api.github.com/repos/example/other/check-runs/77";
  }, /no valid check-run reference/);
});
