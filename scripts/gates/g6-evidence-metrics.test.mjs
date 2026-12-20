import assert from "node:assert/strict";
import { test } from "node:test";
import { validMetrics } from "./g6-evidence-metrics-fixture.mjs";
import { loadSloAllowed, pitrAllowed, verifyG6Metrics, verifySolverBenchmark } from "./g6-evidence-metrics.mjs";

const commit = "1".repeat(40);

function rejects(change, diagnostic) {
  const metrics = validMetrics(commit);
  change(metrics);
  assert.throws(() => verifyG6Metrics(metrics, commit), diagnostic);
}

test("accepts complete observations at the passing boundaries without mutating them", () => {
  const metrics = validMetrics(commit);
  const original = structuredClone(metrics);
  assert.doesNotThrow(() => verifyG6Metrics(metrics, commit));
  assert.deepEqual(metrics, original);
  assert.equal(verifySolverBenchmark(metrics.prerequisites.solver_benchmark, commit), 1_799_999);

  metrics.horizondb.resources.pool = metrics.horizondb.resources.pool.toUpperCase();
  metrics.horizondb.network.connection_endpoint_id = metrics.horizondb.resources.private_endpoint.toUpperCase();
  metrics.horizondb.network.endpoint_service_id = metrics.horizondb.resources.cluster.toUpperCase();
  assert.doesNotThrow(() => verifyG6Metrics(metrics, commit));
});

test("requires complete sections and lowercase source hashes", () => {
  rejects((m) => { delete m.stamp; }, /metrics\.stamp: required field/);
  rejects((m) => { m.coverage.extra = {}; }, /metrics\.coverage: unexpected fields/);
  rejects((m) => { delete m.prerequisites.source_sha256; }, /prerequisites\.source_sha256/);
  rejects((m) => { m.load.source_sha256 = "A".repeat(64); }, /load\.source_sha256/);
  rejects((m) => { m.stamp.source_sha256 += "\n"; }, /stamp\.source_sha256/);
});

test("coverage uses exact nonzero denominators and rejects excess or rounded-up numerators", () => {
  rejects((m) => { m.coverage.rust_lines = { covered: 0, total: 0 }; }, /rust_lines\.total/);
  rejects((m) => { m.coverage.postgres_assertions.covered = 101; }, /postgres_assertions\.covered/);
  rejects((m) => { m.coverage.postgres_assertions.covered = 99; }, /postgres_assertions: must be at least 100%/);
  rejects((m) => {
    const total = Number.MAX_SAFE_INTEGER;
    m.coverage.rust_lines = { covered: Number(BigInt(total) * 90n / 100n), total };
  }, /rust_lines: must be at least 90%/);
});

test("production load requires nearest-rank search p95, batch maximum, and exact error rate", () => {
  rejects((m) => { m.load.search_samples_us[1] = 120_000; }, /search_samples_us p95/);
  for (const duration of [1_800_000, 1_800_001]) {
    rejects((m) => { m.load.batch_samples_us[0] = duration; }, /batch_samples_us max/);
  }
  rejects((m) => { m.load.batch_samples_us.pop(); }, /batch_samples_us: expected at least 30 samples/);
  rejects((m) => { m.load.search_samples_us[0] = 0; }, /search_samples_us\[0\]/);
  rejects((m) => { m.load.requests = 0; }, /load\.requests/);
  rejects((m) => { m.load.requests = 10_000; }, /less than 0\.01%/);

  const summary = { search_p95_us: 119_999, batch_max_us: 1_799_999, errors: 900_719_925_474 };
  assert.equal(loadSloAllowed({ ...summary, requests: 9_007_199_254_740_001 }), true);
  assert.equal(loadSloAllowed({ ...summary, requests: 9_007_199_254_740_000 }), false);
});

test("Stamp migration must exercise old-generation writes and fence all of them", () => {
  rejects((m) => { m.stamp.old_generation_writes = m.stamp.fenced_writes = 0; }, /old_generation_writes/);
  rejects((m) => { m.stamp.fenced_writes -= 1; }, /fenced_writes: must equal/);
  rejects((m) => { m.stamp.physical_isolation_verified = "true"; }, /physical_isolation_verified/);
  rejects((m) => { m.stamp.lost_transactions = 1; }, /lost_transactions/);
});

test("PITR requires all four systems, ordered clocks, strict limits, and complete quarantine", () => {
  rejects((m) => { m.pitr.systems[0] = "blob"; }, /pitr\.systems/);
  rejects((m) => { m.pitr.restore_point_ms = m.pitr.incident_ms + 1; }, /restore_point_ms/);
  rejects((m) => { m.pitr.resumed_ms = m.pitr.incident_ms - 1; }, /resumed_ms/);
  rejects((m) => { m.pitr.restore_point_ms -= 1; }, /pitr\.RPO/);
  rejects((m) => { m.pitr.resumed_ms += 1; }, /pitr\.RTO/);
  rejects((m) => { m.pitr.expected_discrepancies = m.pitr.quarantined_discrepancies = 0; }, /expected_discrepancies/);
  rejects((m) => { m.pitr.quarantined_discrepancies -= 1; }, /quarantined_discrepancies/);

  const { pitr } = validMetrics(commit);
  assert.equal(pitrAllowed(pitr), true);
  assert.equal(pitrAllowed({ ...pitr, unexpected_quarantines: 1 }), false);
});

test("HorizonDB verifies ARM resource types and their declared parent hierarchy", () => {
  rejects((m) => { m.horizondb.resources.cluster = "synthetic-cluster"; }, /resources\.cluster: expected.*ARM ID/);
  rejects((m) => { m.horizondb.resources.pool = m.horizondb.resources.cluster; }, /resources\.pool: expected/);
  rejects((m) => { m.horizondb.resources.pool = m.horizondb.resources.pool.replace("synthetic-cluster", "other-cluster"); }, /pool: must belong/);
  rejects((m) => { m.horizondb.resources.parameter_group = m.horizondb.resources.parameter_group.replace("01234567-", "89abcdef-"); }, /parameter_group: must share/);
  rejects((m) => { m.horizondb.resources.password_method = m.horizondb.resources.password_method.replace("passwordMethod", "entra"); }, /resources\.password_method: expected/);
  rejects((m) => {
    const resources = m.horizondb.resources;
    resources.private_endpoint_connection = resources.private_endpoint_connection.replace("synthetic-cluster", "other-cluster");
  }, /private_endpoint_connection: must belong/);
  rejects((m) => { m.horizondb.preloaded_libraries.pop(); }, /preloaded_libraries/);
  rejects((m) => { m.horizondb.schemas.pop(); }, /schemas/);
  rejects((m) => { m.horizondb.production_smoke_verified = false; }, /production_smoke_verified/);
});

test("HorizonDB requires a ready, approved read-write private endpoint that the runtime actually uses", () => {
  rejects((m) => { delete m.horizondb.network; }, /horizondb\.network: required field/);
  rejects((m) => { m.horizondb.resources.private_endpoint = m.horizondb.resources.cluster; }, /private_endpoint: expected.*Microsoft.Network/);
  for (const [field, invalid] of [
    ["public_access", "Enabled"], ["connection_status", "Pending"], ["endpoint_state", "Failed"],
    ["endpoint_group_ids", ["synthetic-pool"]], ["endpoint_group_ids", ["synthetic-cluster", "synthetic-pool"]],
    ["runtime_private_path_verified", false],
  ]) {
    rejects((m) => { m.horizondb.network[field] = invalid; }, new RegExp(`horizondb\\.network\\.${field}:`));
  }
  for (const field of ["connection_endpoint_id", "endpoint_service_id"]) {
    rejects((m) => { m.horizondb.network[field] += "-other"; }, new RegExp(`${field}: must match`));
  }
});

test("G3-4 rejects stale SHA, a pruned workload, and incorrect or boundary p95", () => {
  rejects((m) => { m.prerequisites.solver_benchmark.commit = "2".repeat(40); }, /benchmark\.commit:.*does not match/);
  const report = validMetrics(commit).prerequisites.solver_benchmark;
  assert.throws(() => verifySolverBenchmark([report], commit), /expected an object/);
  assert.throws(() => verifySolverBenchmark(report, "1".repeat(7)), /full lowercase Git commit SHA/);
  const workload = report.workloads.connected_exact_kernel;
  workload.outcome.retained_edges -= 1;
  assert.throws(() => verifySolverBenchmark(report, commit), /unpruned connected workload/);
  workload.outcome.retained_edges += 1;
  workload.samples_us[1] = 1_800_000;
  assert.throws(() => verifySolverBenchmark(report, commit), /reported p95 disagrees/);
  workload.p95_us = 1_800_000;
  assert.throws(() => verifySolverBenchmark(report, commit), /p95 must be less than 1800000/);
});

test("G6 requires correctly scoped mutation reports for both packages", () => {
  rejects((m) => { delete m.prerequisites.mutations.security; }, /mutations\.security/);
  rejects((m) => { m.prerequisites.mutations.solver = m.prerequisites.mutations.security; }, /mutations\.solver/);
  rejects((m) => { m.prerequisites.mutations.security.commit = "2".repeat(40); }, /mutations\.security/);
});

test("Wasm and Fabric prerequisites cannot pass with incomplete observations", () => {
  rejects((m) => { delete m.prerequisites.wasm.macos; }, /wasm\.macos/);
  rejects((m) => { m.prerequisites.wasm.linux.iterations -= 1; }, /linux\.iterations/);
  rejects((m) => { m.prerequisites.wasm.macos.over_budget_calls = 1; }, /macos\.over_budget_calls/);
  rejects((m) => { delete m.prerequisites.wasm.macos.fuzz; }, /macos\.fuzz/);
  rejects((m) => { m.prerequisites.wasm.macos.fuzz = m.prerequisites.wasm.linux.fuzz; }, /macos\.fuzz/);
  rejects((m) => { m.prerequisites.wasm.linux.iterations += 1; }, /linux\.fuzz/);
  rejects((m) => { delete m.prerequisites.wasm.linux.timing; }, /linux\.timing/);
  rejects((m) => { m.prerequisites.wasm.macos.timing = m.prerequisites.wasm.linux.timing; }, /wasm\.macos\.timing/);
  rejects((m) => { m.prerequisites.wasm.linux.timing.commit = "2".repeat(40); }, /wasm\.linux\.timing/);
  rejects((m) => { m.prerequisites.fabric.partitions_scanned -= 1; }, /partitions_scanned/);
  rejects((m) => { m.prerequisites.fabric.pii_findings = 1; }, /pii_findings/);
  rejects((m) => { m.prerequisites.fabric.live_causal_checks = { total: 0, passed: 0 }; }, /live_causal_checks\.total/);
  rejects((m) => { m.prerequisites.fabric.isolation_checks.passed = 0; }, /isolation_checks\.passed/);
});

test("signed Fabric metrics require exact lowercase digests for every original", () => {
  const path = /prerequisites\.fabric\.scan_sha256/;
  rejects((m) => { delete m.prerequisites.fabric.scan_sha256; }, path);
  rejects((m) => { m.prerequisites.fabric.scan_sha256.extra = "a".repeat(64); }, path);
  for (const name of ["inventory", "scan"]) {
    const diagnostic = new RegExp(`${path.source}\\.${name}`);
    rejects((m) => { delete m.prerequisites.fabric.scan_sha256[name]; }, diagnostic);
    rejects((m) => { m.prerequisites.fabric.scan_sha256[name] = "A".repeat(64); }, diagnostic);
    rejects((m) => { m.prerequisites.fabric.scan_sha256[name] = "a".repeat(63); }, diagnostic);
  }
  for (const field of ["cohort_sha256", "causal_sha256"]) {
    const diagnostic = new RegExp(`prerequisites\\.fabric\\.${field}`);
    rejects((m) => { delete m.prerequisites.fabric[field]; }, diagnostic);
    for (const invalid of ["A".repeat(64), "a".repeat(63), { digest: "a".repeat(64) }]) {
      rejects((m) => { m.prerequisites.fabric[field] = invalid; }, diagnostic);
    }
  }
});
