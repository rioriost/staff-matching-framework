import { verifyRustMutationEvidence } from "./verify-rust-mutations.mjs";
import { minBatchSamples, minSearchSamples } from "./verify-load-source.mjs";
import { verifyWasmFuzz } from "./verify-wasm-fuzz.mjs";
import { verifyWasmTiming } from "./verify-wasm-timing.mjs";

const SOURCE = "source_sha256";
const SHA256 = /^[0-9a-f]{64}$/;
const COVERAGE_PERCENT = {
  rust_lines: 90,
  rust_branches: 85,
  security_lines: 95,
  security_branches: 90,
  solver_lines: 92,
  solver_branches: 88,
  wasm_lines: 90,
  api_lines: 88,
  api_branches: 82,
  portal_lines: 85,
  portal_branches: 80,
  postgres_assertions: 100,
};
const PITR_SYSTEMS = ["control_plane", "horizondb", "blob", "onelake"];
const PRELOADED_LIBRARIES = ["vector", "pg_search", "age", "postgis", "pg_durable", "azure_ai"];
const SCHEMAS = ["saas_control", "industry_master", "contract_finance", "matching_core", "pii_vault"];
const ARM_SCOPE = /^(\/subscriptions\/[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\/resourceGroups\/([^/]+)\/providers\/([a-z.]+))\/(.+)$/i;
const ARM_GROUP = /^[\p{L}\p{N}_.()-]{1,90}$/u;
const ARM_NAME = /^[a-z0-9_-](?:[a-z0-9_.-]{0,126}[a-z0-9_-])?$/i;

function fail(path, message) {
  throw new Error(`G6 ${path}: ${message}`);
}

function record(value, path, keys) {
  if (value === null || typeof value !== "object" ||
      ![Object.prototype, null].includes(Object.getPrototypeOf(value))) {
    fail(path, "expected an object");
  }
  if (keys) {
    for (const key of keys) {
      if (!Object.hasOwn(value, key)) fail(`${path}.${key}`, "required field is missing");
    }
    if (Reflect.ownKeys(value).length !== keys.length) fail(path, "unexpected fields");
  }
  return value;
}

function digest(value, path) {
  if (typeof value !== "string" || !SHA256.test(value)) {
    fail(path, "expected a 64-character lowercase SHA-256 digest");
  }
}

function section(metrics, key, keys) {
  const path = `metrics.${key}`;
  const value = record(metrics[key], path, [SOURCE, ...keys]);
  digest(value[SOURCE], `${path}.${SOURCE}`);
  return value;
}

function isInteger(value, min = 0, max = Number.MAX_SAFE_INTEGER) {
  return Number.isSafeInteger(value) && value >= min && value <= max;
}

function integer(value, path, min) {
  if (!isInteger(value, min)) {
    fail(path, `expected a safe integer of at least ${min ?? 0}`);
  }
}

function exact(value, path, expected) {
  if (value !== expected) fail(path, `expected ${JSON.stringify(expected)}`);
}

function exactSet(value, path, expected) {
  if (!Array.isArray(value) || value.length !== expected.length ||
      expected.some((item) => !value.includes(item))) {
    fail(path, `expected exactly ${expected.join(", ")} (any order)`);
  }
}

function latencySamples(samples, path, minimumSamples, allowUnsafeIntegers = false) {
  if (!Array.isArray(samples) || samples.length < minimumSamples) {
    fail(path, `expected at least ${minimumSamples} samples`);
  }
  for (const [index, value] of samples.entries()) {
    if (!Number.isInteger(value) || value < 1 || (!allowUnsafeIntegers && !Number.isSafeInteger(value))) {
      fail(`${path}[${index}]`, "expected a positive integer sample in microseconds");
    }
  }
  return samples;
}

function p95(samples) {
  const sorted = [...samples].sort((a, b) => a - b);
  return sorted[Math.ceil(sorted.length * 95 / 100) - 1];
}

function verifyCommit(commit) {
  if (typeof commit !== "string" || !/^(?:[0-9a-f]{40}|[0-9a-f]{64})$/.test(commit)) {
    fail("commit", "expected a full lowercase Git commit SHA");
  }
}

function verifyCoverage(metrics) {
  const coverage = section(metrics, "coverage", Object.keys(COVERAGE_PERCENT));
  for (const [name, percent] of Object.entries(COVERAGE_PERCENT)) {
    const path = `metrics.coverage.${name}`;
    const { covered, total } = record(coverage[name], path, ["covered", "total"]);
    integer(total, `${path}.total`, 1);
    if (!isInteger(covered, 0, total)) fail(`${path}.covered`, "expected a nonnegative integer no larger than total");
    if (BigInt(covered) * 100n < BigInt(total) * BigInt(percent)) {
      fail(path, `must be at least ${percent}%`);
    }
  }
}

function loadSloProblem(summary) {
  const { search_p95_us, batch_max_us, requests, errors } = summary ?? {};
  if (!isInteger(requests, 1)) return ["requests", "expected a positive safe integer"];
  if (!isInteger(errors, 0, requests)) return ["errors", "expected a nonnegative integer no larger than requests"];
  if (BigInt(errors) * 10_000n >= BigInt(requests)) return ["errors", "errors per request must be less than 0.01%"];
  if (!isInteger(search_p95_us, 1, 119_999)) return ["search_samples_us p95", "must be a positive integer less than 120000 µs"];
  if (!isInteger(batch_max_us, 1, 1_799_999)) return ["batch_samples_us max", "must be a positive integer less than 1800000 µs"];
}

export function loadSloAllowed(summary) {
  return loadSloProblem(summary) === undefined;
}

function verifyLoad(metrics) {
  const load = section(metrics, "load", [
    "tool", "staff", "jobs", "concurrent_operators", "batch_items",
    "requests", "errors", "search_samples_us", "batch_samples_us", "evaluation_sha256",
  ]);
  const path = "metrics.load";
  const originals = record(load.evaluation_sha256, `${path}.evaluation_sha256`, ["actors", "before", "after"]);
  for (const [name, sha] of Object.entries(originals)) digest(sha, `${path}.evaluation_sha256.${name}`);
  exact(load.tool, `${path}.tool`, "Azure Load Testing");
  integer(load.staff, `${path}.staff`, 100_000);
  integer(load.jobs, `${path}.jobs`, 20_000);
  integer(load.concurrent_operators, `${path}.concurrent_operators`, 500);
  integer(load.batch_items, `${path}.batch_items`, 10_000);
  const summary = {
    search_p95_us: p95(latencySamples(load.search_samples_us, `${path}.search_samples_us`, minSearchSamples)),
    batch_max_us: latencySamples(load.batch_samples_us, `${path}.batch_samples_us`, minBatchSamples)
      .reduce((max, sample) => Math.max(max, sample), 0),
    requests: load.requests,
    errors: load.errors,
  };
  if (!loadSloAllowed(summary)) {
    const [field, reason] = loadSloProblem(summary);
    fail(`${path}.${field}`, reason);
  }
}

function verifyStamp(metrics) {
  const stamp = section(metrics, "stamp", [
    "source_mode", "target_mode", "physical_isolation_verified", "requests",
    "downtime_ms", "lost_transactions", "old_generation_writes", "fenced_writes",
  ]);
  const path = "metrics.stamp";
  exact(stamp.source_mode, `${path}.source_mode`, "shared_rls");
  exact(stamp.target_mode, `${path}.target_mode`, "deployment_stamp");
  exact(stamp.physical_isolation_verified, `${path}.physical_isolation_verified`, true);
  integer(stamp.requests, `${path}.requests`, 1);
  exact(stamp.downtime_ms, `${path}.downtime_ms`, 0);
  exact(stamp.lost_transactions, `${path}.lost_transactions`, 0);
  integer(stamp.old_generation_writes, `${path}.old_generation_writes`, 1);
  if (stamp.fenced_writes !== stamp.old_generation_writes) {
    fail(`${path}.fenced_writes`, "must equal old_generation_writes");
  }
}

function pitrProblem(summary) {
  const pitr = summary ?? {};
  if (!isInteger(pitr.incident_ms)) return ["incident_ms", "expected a nonnegative safe integer"];
  if (!isInteger(pitr.restore_point_ms, 0, pitr.incident_ms)) {
    return ["restore_point_ms", "expected a nonnegative safe integer no later than incident_ms"];
  }
  if (!isInteger(pitr.resumed_ms, pitr.incident_ms)) {
    return ["resumed_ms", "expected a safe integer no earlier than incident_ms"];
  }
  if (pitr.incident_ms - pitr.restore_point_ms >= 300_000) return ["RPO", "must be less than 300000 ms"];
  if (pitr.resumed_ms - pitr.incident_ms >= 1_800_000) return ["RTO", "must be less than 1800000 ms"];
  if (!isInteger(pitr.expected_discrepancies, 1)) return ["expected_discrepancies", "expected a positive safe integer"];
  if (pitr.quarantined_discrepancies !== pitr.expected_discrepancies) {
    return ["quarantined_discrepancies", "must equal expected_discrepancies"];
  }
  if (pitr.unexpected_quarantines !== 0) return ["unexpected_quarantines", "expected 0"];
}

export function pitrAllowed(summary) {
  return pitrProblem(summary) === undefined;
}

function verifyPitr(metrics) {
  const pitr = section(metrics, "pitr", [
    "systems", "incident_ms", "restore_point_ms", "resumed_ms",
    "expected_discrepancies", "quarantined_discrepancies", "unexpected_quarantines",
  ]);
  const path = "metrics.pitr";
  exactSet(pitr.systems, `${path}.systems`, PITR_SYSTEMS);
  if (!pitrAllowed(pitr)) {
    const [field, reason] = pitrProblem(pitr);
    fail(`${path}.${field}`, reason);
  }
}

function armId(value, path, provider, types) {
  const match = typeof value === "string" && ARM_SCOPE.exec(value);
  if (!match || !ARM_GROUP.test(match[2]) || match[2].endsWith(".") ||
      match[3].toLowerCase() !== provider.toLowerCase()) {
    fail(path, `expected a resource-group scoped ${provider} ARM ID`);
  }
  const parts = match[4].split("/");
  if (parts.length !== types.length * 2 ||
      types.some((type, index) => parts[index * 2].toLowerCase() !== type || !ARM_NAME.test(parts[index * 2 + 1])) ||
      (types.at(-1) === "authentications" && parts.at(-1).toLowerCase() !== "passwordmethod")) {
    fail(path, `expected a ${provider} ${types.join("/")} resource ID`);
  }
  return { scope: match[1].toLowerCase(), id: value.toLowerCase(), name: parts.at(-1).toLowerCase() };
}

export function verifyHorizonDb(metrics) {
  const horizon = section(metrics, "horizondb", [
    "resources", "cluster_state", "pool_state", "parameters_sync_status", "preloaded_libraries",
    "schemas", "all_candidate_mcmf_verified", "three_party_ledger_verified", "production_smoke_verified", "network",
  ]);
  const path = "metrics.horizondb";
  const resourcesPath = `${path}.resources`;
  const resources = record(horizon.resources, resourcesPath,
    ["cluster", "pool", "parameter_group", "password_method", "private_endpoint_connection", "private_endpoint"]);
  const id = (key, ...types) => armId(resources[key], `${resourcesPath}.${key}`, "Microsoft.HorizonDb", types);
  const cluster = id("cluster", "clusters");
  const pool = id("pool", "clusters", "pools");
  const parameters = id("parameter_group", "parametergroups");
  const password = id("password_method", "clusters", "authentications");
  const connection = id("private_endpoint_connection", "clusters", "privateendpointconnections");
  const endpoint = armId(resources.private_endpoint, `${resourcesPath}.private_endpoint`, "Microsoft.Network", ["privateendpoints"]);
  if (parameters.scope !== cluster.scope) {
    fail(`${resourcesPath}.parameter_group`, "must share the cluster's subscription and resource group");
  }
  if (!pool.id.startsWith(`${cluster.id}/pools/`)) {
    fail(`${resourcesPath}.pool`, "must belong to the declared cluster");
  }
  if (!password.id.startsWith(`${cluster.id}/authentications/`)) {
    fail(`${resourcesPath}.password_method`, "must belong to the declared cluster");
  }
  if (!connection.id.startsWith(`${cluster.id}/privateendpointconnections/`)) {
    fail(`${resourcesPath}.private_endpoint_connection`, "must belong to the declared cluster");
  }
  exact(horizon.cluster_state, `${path}.cluster_state`, "Ready");
  exact(horizon.pool_state, `${path}.pool_state`, "Ready");
  exact(horizon.parameters_sync_status, `${path}.parameters_sync_status`, "InSync");
  exactSet(horizon.preloaded_libraries, `${path}.preloaded_libraries`, PRELOADED_LIBRARIES);
  exactSet(horizon.schemas, `${path}.schemas`, SCHEMAS);
  exact(horizon.all_candidate_mcmf_verified, `${path}.all_candidate_mcmf_verified`, true);
  exact(horizon.three_party_ledger_verified, `${path}.three_party_ledger_verified`, true);
  exact(horizon.production_smoke_verified, `${path}.production_smoke_verified`, true);
  const networkPath = `${path}.network`;
  const network = record(horizon.network, networkPath, [
    "public_access", "connection_status", "endpoint_state", "connection_endpoint_id",
    "endpoint_service_id", "endpoint_group_ids", "runtime_private_path_verified",
  ]);
  exact(network.public_access, `${networkPath}.public_access`, "Disabled");
  exact(network.connection_status, `${networkPath}.connection_status`, "Approved");
  exact(network.endpoint_state, `${networkPath}.endpoint_state`, "Succeeded");
  exact(network.runtime_private_path_verified, `${networkPath}.runtime_private_path_verified`, true);
  const connectionEndpoint = armId(network.connection_endpoint_id, `${networkPath}.connection_endpoint_id`,
    "Microsoft.Network", ["privateendpoints"]);
  if (connectionEndpoint.id !== endpoint.id) {
    fail(`${networkPath}.connection_endpoint_id`, "must match the declared private endpoint");
  }
  const endpointService = armId(network.endpoint_service_id, `${networkPath}.endpoint_service_id`,
    "Microsoft.HorizonDb", ["clusters"]);
  if (endpointService.id !== cluster.id) {
    fail(`${networkPath}.endpoint_service_id`, "must match the declared cluster");
  }
  exactSet(network.endpoint_group_ids, `${networkPath}.endpoint_group_ids`, [cluster.name]);
}

// Match the workload policy in verify-gate.sh G3-4 without requiring fields it ignores.
export function verifySolverBenchmark(report, commit) {
  verifyCommit(commit);
  const path = "metrics.prerequisites.solver_benchmark";
  record(report, path);
  if (report.commit !== commit) {
    fail(`${path}.commit`, "G3-4 benchmark commit does not match the candidate commit");
  }
  if (report.logical_cpus !== 8 || report.rayon_threads !== 8) {
    fail(path, "G3-4 requires an 8 vCPU worker and 8 Rayon threads");
  }
  if (report.profile !== "release" || report.database !== false || report.plugins !== false ||
      report.staff !== 10_000 || report.jobs !== 1_000) {
    fail(path, "G3-4 requires the release solver-only scale workload");
  }
  const workloads = record(report.workloads, `${path}.workloads`);
  const workloadPath = `${path}.workloads.connected_exact_kernel`;
  const workload = record(workloads.connected_exact_kernel, workloadPath);
  const outcome = record(workload.outcome, `${workloadPath}.outcome`);
  if (outcome.components !== 1 || outcome.eligible_edges !== 25_000 ||
      outcome.retained_edges !== outcome.eligible_edges || outcome.assigned_pairs !== 2_000 ||
      outcome.total_utility_bp !== 19_999_000 || outcome.expected_utility_bp !== outcome.total_utility_bp ||
      outcome.optimality_scope !== "all_eligible_candidates") {
    fail(`${workloadPath}.outcome`, "G3-4 requires the unpruned connected workload with the exact optimum");
  }
  const measured = p95(latencySamples(workload.samples_us, `${workloadPath}.samples_us`, 30, true));
  if (workload.p95_us !== measured) fail(`${workloadPath}.p95_us`, "reported p95 disagrees with raw samples");
  if (measured >= 1_800_000) fail(`${workloadPath}.p95_us`, "p95 must be less than 1800000 µs");
  return measured;
}

function verifyPrerequisites(metrics, commit) {
  const prerequisites = section(metrics, "prerequisites", ["solver_benchmark", "mutations", "wasm", "fabric"]);
  const path = "metrics.prerequisites";
  verifySolverBenchmark(prerequisites.solver_benchmark, commit);
  const mutations = record(prerequisites.mutations, `${path}.mutations`, ["security", "solver"]);
  for (const [name, packageName] of [
    ["security", "staff-matching-security-guard"], ["solver", "staff-matching-solver"],
  ]) {
    try {
      verifyRustMutationEvidence(mutations[name], packageName, commit);
    } catch (error) {
      fail(`${path}.mutations.${name}`, error.message);
    }
  }
  const wasm = record(prerequisites.wasm, `${path}.wasm`, ["linux", "macos"]);
  for (const os of ["linux", "macos"]) {
    const platformPath = `${path}.wasm.${os}`;
    const stability = record(wasm[os], platformPath, ["iterations", "crashes", "leaks", "over_budget_calls", "fuzz", "timing"]);
    integer(stability.iterations, `${platformPath}.iterations`, 1_000_000);
    for (const field of ["crashes", "leaks", "over_budget_calls"]) {
      exact(stability[field], `${platformPath}.${field}`, 0);
    }
    try {
      verifyWasmFuzz(stability.fuzz, commit, os, stability.iterations);
    } catch (error) {
      fail(`${platformPath}.fuzz`, error.message);
    }
    try {
      verifyWasmTiming(stability.timing, commit, os);
    } catch (error) {
      fail(`${platformPath}.timing`, error.message);
    }
  }
  const checks = ["small_cohort_checks", "isolation_checks", "live_causal_checks"];
  const fabricPath = `${path}.fabric`;
  const fabric = record(prerequisites.fabric, fabricPath, [
    "partitions_total", "partitions_scanned", "pii_findings", "scan_sha256", "cohort_sha256", "causal_sha256", ...checks,
  ]);
  const scanDigests = record(fabric.scan_sha256, `${fabricPath}.scan_sha256`, ["inventory", "scan"]);
  for (const name of ["inventory", "scan"]) digest(scanDigests[name], `${fabricPath}.scan_sha256.${name}`);
  digest(fabric.cohort_sha256, `${fabricPath}.cohort_sha256`);
  digest(fabric.causal_sha256, `${fabricPath}.causal_sha256`);
  integer(fabric.partitions_total, `${fabricPath}.partitions_total`, 1);
  if (fabric.partitions_scanned !== fabric.partitions_total) {
    fail(`${fabricPath}.partitions_scanned`, "must equal partitions_total");
  }
  exact(fabric.pii_findings, `${fabricPath}.pii_findings`, 0);
  for (const name of checks) {
    const checkPath = `${fabricPath}.${name}`;
    const { passed, total } = record(fabric[name], checkPath, ["passed", "total"]);
    integer(total, `${checkPath}.total`, 1);
    if (passed !== total) fail(`${checkPath}.passed`, "all checks must pass");
  }
}

// Verify signed observations, not the provenance of the underlying reports or the live Azure resources.
export function verifyG6Metrics(metrics, commit) {
  record(metrics, "metrics", ["coverage", "load", "stamp", "pitr", "horizondb", "prerequisites"]);
  verifyCoverage(metrics);
  verifyLoad(metrics);
  verifyStamp(metrics);
  verifyPitr(metrics);
  verifyHorizonDb(metrics);
  verifyPrerequisites(metrics, commit);
}
