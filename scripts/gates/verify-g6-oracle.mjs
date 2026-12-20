import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { auditActorFixture, auditLoadWindow } from "./audit-g6-load.mjs";
import { collectHorizonDbRuntime } from "./collect-horizondb-runtime.mjs";
import { loadSloAllowed, pitrAllowed, verifyG6Metrics } from "./g6-evidence-metrics.mjs";
import { syntheticLoadCsv, syntheticLoadWorkerLog, syntheticWasmFuzzLog, validMetrics } from "./g6-evidence-metrics-fixture.mjs";
import { commit as hostedCommit, hostedLeanFixture, repository as hostedRepository } from "./hosted-lean-fixture.mjs";
import { syntheticMutationEvidence } from "./rust-mutations-fixture.mjs";
import { drillInWindow, evidenceAdmitted, fabricCausalMatches, fabricCohortsMatch, fabricScanMatches, loadEvaluationScopeMatches, releaseAdmitted, windowAllowed } from "./verify-g6-evidence.mjs";
import { verifyFreshLoadEvaluations } from "./verify-g6-evaluations.mjs";
import { verifyHostedLean } from "./verify-hosted-lean.mjs";
import { encodeLoadSource, verifyLoadSource } from "./verify-load-source.mjs";

const oracle = JSON.parse(readFileSync(0, "utf8"));
const commit = "1".repeat(40);
let count = 0;

function check(group, allowed, cases = oracle[group]) {
  assert.ok(Array.isArray(cases) && cases.some((c) => c.allowed === true) && cases.some((c) => c.allowed === false),
    `${group}: expected accepting and rejecting Lean cases`);
  for (const [index, { allowed: expected, ...input }] of cases.entries()) {
    assert.equal(typeof expected, "boolean");
    assert.equal(allowed(input), expected, `${group} Lean case ${index}`);
    count++;
  }
}

function validates(edit) {
  const metrics = validMetrics(commit);
  edit(metrics);
  try {
    verifyG6Metrics(metrics, commit);
    return true;
  } catch (error) {
    assert.match(error.message, /^G6 metrics\./);
    return false;
  }
}

check("admission", evidenceAdmitted);
check("release", releaseAdmitted);
check("load_evaluation_scope", loadEvaluationScopeMatches);
check("fabric_scan", fabricScanMatches);
check("fabric_cohort_counts", fabricCohortsMatch);
check("fabric_causal_counts", fabricCausalMatches);
check("hosted_lean", (observations) => {
  try {
    verifyHostedLean(hostedRepository, hostedCommit, hostedLeanFixture(observations).api);
    return true;
  } catch (error) {
    assert.match(error.message, /^(?:Candidate |No active strict |No enforcing Lean |Required workflow |GitHub returned |Latest candidate |Lean (?:job|check run) |GitHub example\/framework\/main (?:changed|has no active branch rules))/);
    return false;
  }
});
check("window", windowAllowed);
check("coverage", ({ metric, covered, total }) => validates((m) => {
  m.coverage[metric] = { covered, total };
}));
check("load", loadSloAllowed);
check("load_source", ({ engines, raw_run, signed_run, report, start, end }) => {
  const bytes = encodeLoadSource(raw_run, engines.map(({ rows, batch_marks }, index) => ({
    name: `engine-${String(index + 1).padStart(3, "0")}.csv`, csv: syntheticLoadCsv(rows),
    worker_log: syntheticLoadWorkerLog(batch_marks),
  })));
  try {
    verifyLoadSource(bytes, { load: report, sourceRun: signed_run, start, end });
    return true;
  } catch (error) {
    assert.match(error.message, /^G6 load source: (?:source run |expected at least \d+ successful |samples |(?:requests|errors|search_samples_us|batch_samples_us|batch_items) does not match|engine \d+: (?:batch marker |missing batch markers ))/);
    return false;
  }
});
check("load_actor_fixture", ({ rows }) => {
  const fixture = rows.map(([actor, snapshot]) =>
    `${String(actor).padStart(3, "0")},c0000000-0000-4000-8000-000000000001,${snapshot}\n`).join("");
  try {
    auditActorFixture(fixture);
    return true;
  } catch (error) {
    assert.match(error.message, /^G6 workload audit: (?:expected exactly 500 |actor row \d+: )/);
    return false;
  }
});
const actorSlot = (actor) => String(actor).padStart(3, "0");
const snapshotId = (actor) => `be000000-0000-4000-8000-000000000${actorSlot(actor)}`;
const fixtureJobId = "c0000000-0000-4000-8000-000000000001";
function loadPlanSource(engines, receipt = (actor) => ({ snapshot: actor, recorded: 1001 + actor })) {
  return encodeLoadSource("synthetic/standard-plan", engines.map(({ exports, actors }, i) => ({
    name: `engine-${i + 1}.csv`, csv: syntheticLoadCsv(exports.rows),
    worker_log: syntheticLoadWorkerLog(exports.batch_marks) + actors.map((a) => {
      const actor = actorSlot(a.actor);
      const recorded = receipt(a.actor);
      return `WARN STAFFMATCH_ACTOR_READY actor=${actor} at_ms=${a.ready_ms} evaluate_start_ms=${a.evaluation_started_ms} evaluate_elapsed_ms=${a.evaluation_elapsed_ms} snapshot_id=${snapshotId(recorded.snapshot)} recorded_us=${recorded.recorded}\n` +
        `WARN STAFFMATCH_ACTOR_END actor=${actor} at_ms=${a.ended_ms}\n`;
    }).join(""),
  })));
}
check("load_operator_window", ({ engines }) => {
  try {
    auditLoadWindow(loadPlanSource(engines));
    return true;
  } catch (error) {
    assert.match(error.message, /^(?:G6 workload audit: |G6 load source: expected at least \d+ successful )/);
    return false;
  }
});
const freshVerdictEngines = oracle.load_operator_window.find((c) => c.allowed).engines;
const verdictActors = Buffer.from(Array.from({ length: 500 }, (_, actor) =>
  `${actorSlot(actor)},${fixtureJobId},${snapshotId(actor)}\n`).join(""));
const verdictActorsHash = createHash("sha256").update(verdictActors).digest("hex");
check("load_fresh_verdicts", ({ same_target, before_us, after_us, rows }) => {
  const observation = (before) => Buffer.from(JSON.stringify({
    schema: 1, candidate_commit: commit, fixture_run: "10000000-0000-4000-8000-000000000001",
    tenant_id: "10000000-0000-4000-8000-000000000002", actors_sha256: verdictActorsHash,
    db_target_sha256: (before || same_target ? "a" : "b").repeat(64),
    observed_us: before ? before_us : after_us,
    placement: { generation: "1", mode: "shared_rls" },
    actors: rows.map((r, actor) => ({
      actor: actorSlot(actor), job_id: fixtureJobId, snapshot_id: snapshotId(r.snapshot),
      operator_id: `00000000-0000-4000-8000-000000000${actorSlot(before ? r.before_owner : r.after_owner)}`,
      snapshot_sha256: (before ? r.before_digest : r.after_digest).toString(16).padStart(64, "0"),
      evaluation: (before ? r.prior_exists : r.recorded_us !== null) ?
        { verdict: r.verdict, reason_code: r.reason, recorded_us: r.recorded_us } : null,
    })),
  }));
  const load = loadPlanSource(freshVerdictEngines, (actor) => ({
    snapshot: rows[actor]?.receipt_snapshot ?? actor, recorded: rows[actor]?.receipt_us ?? (1001 + actor),
  }));
  try {
    verifyFreshLoadEvaluations(commit, verdictActors, load, observation(true), observation(false));
    return true;
  } catch (error) {
    assert.match(error.message, /^G6 evaluation evidence: /);
    return false;
  }
});
check("load_workload", ({ search_samples, batch_samples, ...fields }) => validates((m) => {
  Object.assign(m.load, fields, {
    search_samples_us: Array(search_samples).fill(119_999),
    batch_samples_us: Array(batch_samples).fill(1_799_999),
  });
}));
check("stamp", (fields) => validates((m) => Object.assign(m.stamp, fields)));
check("pitr", pitrAllowed);
check("pitr_window", drillInWindow);
check("pitr_systems", ({ systems }) => validates((m) => { m.pitr.systems = systems; }));
check("horizondb", ({ resource_hierarchy_verified, private_endpoint_links_verified, network, ...fields }) => validates((m) => {
  Object.assign(m.horizondb, fields);
  Object.assign(m.horizondb.network, network);
  if (!resource_hierarchy_verified) m.horizondb.resources.pool = m.horizondb.resources.pool.replace("synthetic-cluster", "another-cluster");
  if (!private_endpoint_links_verified) m.horizondb.network.connection_endpoint_id += "-other";
}));
const probeCases = oracle.horizondb_runtime_probe;
assert.ok(probeCases.some((c) => c.allowed === true) && probeCases.some((c) => c.allowed === false),
  "horizondb_runtime_probe: expected accepting and rejecting Lean cases");
for (const [index, { expected, resolved, connected, allowed }] of probeCases.entries()) {
  let calls = 0;
  let actual = true;
  try {
    await collectHorizonDbRuntime(commit, "g6-cluster.rw.id.japaneast.horizondb.azure.com", expected, {
      env: { PGUSER: "probe", PGDATABASE: "test", PGSSLROOTCERT: "/fixture/root.crt", PGPASSFILE: "/fixture/pgpass" },
      resolve: async () => resolved.map((address) => ({ address })),
      run: () => {
        calls++;
        return connected ? { status: 0, stdout: "1\n" } : { status: 2, stdout: "" };
      },
    });
  } catch (error) {
    assert.match(error.message, /^(?:The runtime resolver must |PostgreSQL verify-full probe failed )/);
    actual = false;
  }
  assert.equal(typeof allowed, "boolean");
  assert.equal(actual, allowed, `horizondb_runtime_probe Lean case ${index}`);
  assert.equal(calls, resolved.length > 0 && resolved.every((address) => address === expected) ? 1 : 0);
  count++;
}
for (const platform of ["linux", "macos"]) {
  check(`wasm.${platform}`, (fields) => validates((m) => {
    const stability = m.prerequisites.wasm[platform];
    Object.assign(stability, fields);
    stability.fuzz.log = syntheticWasmFuzzLog(fields.iterations);
  }), oracle.wasm);
  check(`wasm_fuzz.${platform}`, ({
    iterations, progress_iterations, final_iterations, exit_code, complete_log, diagnostic_seen,
  }) => validates((m) => {
    const stability = m.prerequisites.wasm[platform];
    const diagnostic = diagnostic_seen ? "==123==ERROR: LeakSanitizer: detected memory leaks\n" : "";
    const trailer = complete_log ? "" : "partial extra output";
    stability.iterations = iterations;
    stability.fuzz.exit_code = exit_code;
    stability.fuzz.log = diagnostic + syntheticWasmFuzzLog(progress_iterations, final_iterations) + trailer;
  }), oracle.wasm_fuzz);
}
check("wasm_timing", ({
  samples_count, observed_max_ns, reported_max_ns, observed_over_5ms, reported_over_5ms,
  deadline_exceeded_including_warmup,
}) => validates((m) => {
  const samples_ns = Array(samples_count).fill(0);
  if (observed_over_5ms > 0) {
    samples_ns.fill(observed_max_ns, 0, observed_over_5ms);
  } else if (samples_count > 0) {
    samples_ns[0] = observed_max_ns;
  }
  m.prerequisites.wasm.linux.timing.workloads.compliance_fuel_trap = {
    max_ns: reported_max_ns, over_5ms: reported_over_5ms, deadline_exceeded_including_warmup, samples_ns,
  };
}));
check("fabric", (fields) => validates((m) => Object.assign(m.prerequisites.fabric, fields)));
assert.equal(oracle.solver_benchmark?.commit, commit, "solver benchmark oracle candidate");
check("solver_benchmark", ({ report }) => validates((m) => {
  m.prerequisites.solver_benchmark = report;
}), oracle.solver_benchmark.cases);
for (const [name, packageName] of [
  ["security", "staff-matching-security-guard"], ["solver", "staff-matching-solver"],
]) {
  check(`mutations.${name}`, ({
    commit_matches, baseline_success, inventory_consistent, unique_mutants, caught, missed, timeout, unviable,
  }) => validates((metrics) => {
    const evidence = syntheticMutationEvidence(packageName, commit_matches ? commit : "2".repeat(40),
      { caught, missed, timeout, unviable });
    const report = evidence.outcomes;
    if (!baseline_success) report.outcomes[0].summary = "Failure";
    if (!inventory_consistent) report.caught++;
    if (!unique_mutants) report.outcomes[2].scenario = report.outcomes[1].scenario;
    metrics.prerequisites.mutations[name] = evidence;
  }), oracle.mutations);
}

console.log(`[OK] G6 evidence conformance: ${count} Lean oracle cases against the release verifier.`);
