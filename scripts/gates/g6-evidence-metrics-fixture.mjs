import { createHash } from "node:crypto";
import { causalRunFixture } from "../../fabric/causal-run-fixture.mjs";
import { cohortRunFixture } from "../../fabric/cohort-run-fixture.mjs";
import { verifyFabricCohortRun } from "../../fabric/verify-cohort-run.mjs";
import { syntheticMutationEvidence } from "./rust-mutations-fixture.mjs";
import { encodeLoadSource } from "./verify-load-source.mjs";

const fabricLocation = {
  workspaceId: "00000000-0000-0000-0000-000000000002", lakehouseId: "00000000-0000-0000-0000-000000000003",
};
const fabricObservedAtMs = Date.parse("2026-01-07T00:10:00.500Z");

export function syntheticWasmFuzzLog(progressIterations, finalIterations = progressIterations) {
  return `#${progressIterations}\tDONE   cov: 1 ft: 1 corp: 1/1b lim: 512 exec/s: 1 rss: 1Mb\nDone ${finalIterations} runs in 277 second(s)\n`;
}

export function syntheticHorizonDbSource({ resources, network }) {
  return {
    cluster: { id: resources.cluster, properties: { network: { publicAccess: network.public_access } } },
    private_endpoint_connection: {
      id: resources.private_endpoint_connection,
      properties: {
        privateEndpoint: { id: network.connection_endpoint_id },
        privateLinkServiceConnectionState: { status: network.connection_status },
      },
    },
    private_endpoint: {
      id: resources.private_endpoint,
      properties: {
        provisioningState: network.endpoint_state,
        privateLinkServiceConnections: [{ properties: {
          privateLinkServiceId: network.endpoint_service_id, groupIds: network.endpoint_group_ids,
        } }],
      },
    },
    operations: "SYNTHETIC TEST ONLY",
  };
}

export function syntheticOneLakeScan(commit, partitions = 3) {
  const schema = {
    tableId: "00000000-0000-0000-0000-000000000001", deltaVersion: 1,
    schemaSha256: "a".repeat(64), partitionSha256: null, rows: 0,
  };
  const units = [schema, ...Array.from({ length: partitions }, (_, i) => ({
    ...schema, partitionSha256: createHash("sha256").update(`synthetic-partition-${i}`).digest("hex"), rows: i + 1,
  }))];
  const scope = { schemaVersion: 1, candidateRevision: commit, ...fabricLocation };
  const inventory = Buffer.from(JSON.stringify({ ...scope, units }));
  const scan = Buffer.from(JSON.stringify({
    ...scope, inventorySha256: createHash("sha256").update(inventory).digest("hex"),
    units: units.map((unit) => ({
      ...unit, complete: true, findings: unit.partitionSha256 === null
        ? { vaultDerivedColumns: 0, prohibitedColumns: 0 }
        : { names: 0, phoneNumbers: 0, emailAddresses: 0, streetAddresses: 0 },
    })),
  }));
  return { inventory, scan };
}

export function syntheticFabricCohorts(candidateRevision, observedAtMs = fabricObservedAtMs, location = {}) {
  return Buffer.from(JSON.stringify(cohortRunFixture({ candidateRevision, ...fabricLocation, ...location, observedAtMs })));
}

export function syntheticFabricCausal(candidateRevision, observedAtMs = fabricObservedAtMs, scope = {}) {
  const { semanticModelId, dataAgentId } = cohortRunFixture({ candidateRevision, ...fabricLocation, observedAtMs });
  return Buffer.from(JSON.stringify(causalRunFixture({
    candidateRevision, ...fabricLocation, semanticModelId, dataAgentId, ...scope, observedAtMs,
  })));
}

function wasmObservation(commit, os) {
  const workloads = Object.fromEntries(["score", "compliance", "fuel_trap", "compliance_fuel_trap"].map((name) => [name, {
    max_ns: 5_000_000,
    over_5ms: 0,
    deadline_exceeded_including_warmup: 0,
    samples_ns: [5_000_000, ...Array(9_999).fill(100_000)],
  }]));
  return {
    iterations: 1_000_000, crashes: 0, leaks: 0, over_budget_calls: 0,
    fuzz: { commit, os, exit_code: 0, log: syntheticWasmFuzzLog(1_000_000) },
    timing: {
      commit, os, arch: "aarch64", logical_cpus: 4, rustc: "synthetic",
      profile: "release", precompiled_fixture: true, limit_ns: 5_000_000, warmup_per_workload: 3, workloads,
    },
  };
}

// Synthetic test data only. These values do not attest to live infrastructure or any release.
export function validMetrics(commit) {
  const scope = "/subscriptions/01234567-89ab-cdef-0123-456789abcdef/resourceGroups/g6-synthetic/providers/Microsoft.HorizonDb";
  const cluster = `${scope}/clusters/synthetic-cluster`;
  const pool = `${cluster}/pools/synthetic-pool`;
  const endpoint = "/subscriptions/01234567-89ab-cdef-0123-456789abcdef/resourceGroups/g6-network/providers/Microsoft.Network/privateEndpoints/synthetic-endpoint";
  const coverage = (covered) => ({ covered, total: 100 });
  const complete = (count) => ({ passed: count, total: count });
  const cohortBytes = syntheticFabricCohorts(commit);
  const { smallCohort, isolation } = verifyFabricCohortRun(cohortBytes, {
    candidateRevision: commit, ...fabricLocation, startMs: fabricObservedAtMs - 1_000, endMs: fabricObservedAtMs + 1_000,
  });
  const causalBytes = syntheticFabricCausal(commit);
  return {
    coverage: {
      source_sha256: "a".repeat(64),
      rust_lines: coverage(90),
      rust_branches: coverage(85),
      security_lines: coverage(95),
      security_branches: coverage(90),
      solver_lines: coverage(92),
      solver_branches: coverage(88),
      wasm_lines: coverage(90),
      api_lines: coverage(88),
      api_branches: coverage(82),
      portal_lines: coverage(85),
      portal_branches: coverage(80),
      postgres_assertions: coverage(100),
    },
    load: {
      source_sha256: "b".repeat(64),
      evaluation_sha256: { actors: "a".repeat(64), before: "b".repeat(64), after: "c".repeat(64) },
      tool: "Azure Load Testing",
      staff: 100_000,
      jobs: 20_000,
      concurrent_operators: 500,
      batch_items: 10_000,
      requests: 10_001,
      errors: 1,
      search_samples_us: [200_000, ...Array(475).fill(119_999), ...Array(24).fill(200_000)],
      batch_samples_us: Array(30).fill(1_799_999),
    },
    stamp: {
      source_sha256: "c".repeat(64),
      source_mode: "shared_rls",
      target_mode: "deployment_stamp",
      physical_isolation_verified: true,
      requests: 200,
      downtime_ms: 0,
      lost_transactions: 0,
      old_generation_writes: 20,
      fenced_writes: 20,
    },
    pitr: {
      source_sha256: "d".repeat(64),
      systems: ["onelake", "horizondb", "blob", "control_plane"],
      incident_ms: 1_800_000_000_000,
      restore_point_ms: 1_799_999_700_001,
      resumed_ms: 1_800_001_799_999,
      expected_discrepancies: 2,
      quarantined_discrepancies: 2,
      unexpected_quarantines: 0,
    },
    horizondb: {
      source_sha256: "e".repeat(64),
      resources: {
        cluster,
        pool,
        parameter_group: `${scope}/parameterGroups/synthetic-cluster-pg17`,
        password_method: `${cluster}/authentications/passwordMethod`,
        private_endpoint_connection: `${cluster}/privateEndpointConnections/synthetic-connection`,
        private_endpoint: endpoint,
      },
      cluster_state: "Ready",
      pool_state: "Ready",
      parameters_sync_status: "InSync",
      preloaded_libraries: ["vector", "pg_search", "age", "postgis", "pg_durable", "azure_ai"],
      schemas: ["saas_control", "industry_master", "contract_finance", "matching_core", "pii_vault"],
      all_candidate_mcmf_verified: true,
      three_party_ledger_verified: true,
      production_smoke_verified: true,
      network: {
        public_access: "Disabled",
        connection_status: "Approved",
        endpoint_state: "Succeeded",
        connection_endpoint_id: endpoint,
        endpoint_service_id: cluster,
        endpoint_group_ids: ["synthetic-cluster"],
        runtime_private_path_verified: true,
      },
    },
    prerequisites: {
      source_sha256: "f".repeat(64),
      solver_benchmark: {
        commit,
        rustc: "synthetic",
        profile: "release",
        logical_cpus: 8,
        rayon_threads: 8,
        database: false,
        plugins: false,
        staff: 10_000,
        jobs: 1_000,
        workloads: {
          connected_exact_kernel: {
            samples_us: [2_000_000, ...Array(29).fill(1_799_999)],
            p50_us: 1_799_999,
            p95_us: 1_799_999,
            p99_us: 2_000_000,
            outcome: {
              components: 1,
              eligible_edges: 25_000,
              retained_edges: 25_000,
              assigned_pairs: 2_000,
              total_utility_bp: 19_999_000,
              expected_utility_bp: 19_999_000,
              optimality_scope: "all_eligible_candidates",
            },
          },
        },
      },
      mutations: {
        security: syntheticMutationEvidence("staff-matching-security-guard", commit),
        solver: syntheticMutationEvidence("staff-matching-solver", commit),
      },
      wasm: {
        linux: wasmObservation(commit, "linux"),
        macos: wasmObservation(commit, "macos"),
      },
      fabric: {
        partitions_total: 3,
        partitions_scanned: 3,
        pii_findings: 0,
        scan_sha256: Object.fromEntries(Object.entries(syntheticOneLakeScan(commit)).map(
          ([name, bytes]) => [name, createHash("sha256").update(bytes).digest("hex")])),
        cohort_sha256: createHash("sha256").update(cohortBytes).digest("hex"),
        causal_sha256: createHash("sha256").update(causalBytes).digest("hex"),
        small_cohort_checks: complete(smallCohort),
        isolation_checks: complete(isolation),
        live_causal_checks: complete(JSON.parse(causalBytes).cases.length),
      },
    },
  };
}

export function syntheticLoadCsv(rows) {
  return "timeStamp,elapsed,label,success\n" + rows.map(
    ({ started_ms, elapsed_ms, label, success }) => `${started_ms},${elapsed_ms},${label},${success}\n`,
  ).join("");
}

export function syntheticLoadWorkerLog(marks) {
  return marks.map(({ started_ms, elapsed_ms, candidate_staff }) =>
    `2026-01-07 00:10:00,000 WARN synthetic: STAFFMATCH_BATCH_OK start_ms=${started_ms} elapsed_ms=${elapsed_ms} candidate_staff=${candidate_staff}\n`,
  ).join("");
}

export function syntheticLoadEvidence(source_run, started) {
  const engine = (name, samples) => {
    const rows = samples.map(([label, elapsed_ms, candidate_staff], index) => ({
      started_ms: started + index, elapsed_ms, label, success: true, candidate_staff,
    }));
    return { name, csv: syntheticLoadCsv(rows),
      worker_log: syntheticLoadWorkerLog(rows.filter((row) => row.label === "staffmatch-batch")) };
  };
  const engines = [
    engine("engine-1.csv", [...Array(250).fill(["staffmatch-search", 119]), ["staffmatch-evaluate", 50]]),
    engine("engine-2.csv", [...Array(250).fill(["staffmatch-search", 110]),
      ...Array(29).fill(["staffmatch-batch", 1799, 10_500]), ["staffmatch-batch", 1799, 10_000]]),
  ];
  return {
    engines,
    bytes: Buffer.from(JSON.stringify({ source_run, engines })),
    metrics: {
      requests: 531, errors: 0, search_samples_us: [...Array(250).fill(119_000), ...Array(250).fill(110_000)],
      batch_samples_us: Array(30).fill(1_799_000), batch_items: 10_000,
    },
  };
}

// Synthetic test data only: the database clock is independent of the JMeter clocks.
export function syntheticQualifiedLoadEvidence(sourceRun, baseMs, commit) {
  const uuid = (kind, index) => `${kind}0000000-0000-4000-8000-${String(index + 1).padStart(12, "0")}`;
  const baseUs = baseMs * 1_000;
  const fixture = Array.from({ length: 500 }, (_, index) => ({
    actor: String(index).padStart(3, "0"),
    job_id: uuid("a", index), snapshot_id: uuid("b", index), operator_id: uuid("c", index),
    snapshot_sha256: createHash("sha256").update(String(index)).digest("hex"),
    evaluation: { verdict: "ACCEPT", reason_code: "VERIFIED_REQUIREMENTS", recorded_us: baseUs + 200 + index },
  }));
  const actors = Buffer.from(fixture.map(({ actor, job_id, snapshot_id }) =>
    `${actor},${job_id},${snapshot_id}\n`).join(""));
  const observation = {
    schema: 1, candidate_commit: commit, fixture_run: uuid("d", 0), tenant_id: uuid("e", 0),
    actors_sha256: createHash("sha256").update(actors).digest("hex"), db_target_sha256: "f".repeat(64),
    placement: { generation: "1", mode: "shared_rls" },
  };
  const before = Buffer.from(JSON.stringify({ ...observation, observed_us: baseUs + 100,
    actors: fixture.map((row) => ({ ...row, evaluation: null })) }));
  const after = Buffer.from(JSON.stringify({ ...observation, observed_us: baseUs + 800, actors: fixture }));
  const sample = (started_ms, elapsed_ms, label) => ({ started_ms, elapsed_ms, label, success: true });
  const batchStart = baseMs + 520;
  const batches = Array.from({ length: 30 }, (_, index) => ({
    ...sample(batchStart + index, 1, "staffmatch-batch"), candidate_staff: index === 29 ? 10_000 : 10_500,
  }));
  const engines = Array.from({ length: 5 }, (_, engine) => {
    const engineActors = fixture.slice(engine * 100, (engine + 1) * 100);
    const rows = [];
    const ready = engineActors.map(({ actor, snapshot_id, evaluation }) => {
      const start = baseMs + Number(actor) + 1;
      rows.push(sample(start, 1, "staffmatch-evaluate"), sample(start + 1, 10, "staffmatch-search"));
      return `STAFFMATCH_ACTOR_READY actor=${actor} at_ms=${start + 1} evaluate_start_ms=${start} evaluate_elapsed_ms=1 snapshot_id=${snapshot_id} recorded_us=${evaluation.recorded_us}\n`;
    }).join("");
    const end = engineActors.map(({ actor }) =>
      `STAFFMATCH_ACTOR_END actor=${actor} at_ms=${batchStart + batches.length + 1}\n`).join("");
    const engineBatches = engine === 0 ? batches : [];
    return {
      name: `engine-${engine + 1}.csv`, csv: syntheticLoadCsv([...rows, ...engineBatches]),
      worker_log: ready + syntheticLoadWorkerLog(engineBatches) + end,
    };
  });
  return {
    engines, bytes: encodeLoadSource(sourceRun, engines), evaluations: { actors, before, after },
    metrics: {
      requests: 1_030, errors: 0, search_samples_us: Array(500).fill(10_000),
      batch_samples_us: Array(30).fill(1_000), batch_items: 10_000,
    },
  };
}
