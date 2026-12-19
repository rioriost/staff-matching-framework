import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { generateKeyPairSync, sign } from "node:crypto";
import { test } from "node:test";
import { validMetrics } from "./g6-evidence-metrics-fixture.mjs";
import { verifyG6Evidence } from "./verify-g6-evidence.mjs";

const commit = "1".repeat(40);
const now = Date.parse("2026-01-08T00:00:00Z");
const { privateKey, publicKey } = generateKeyPairSync("ed25519");
const policy = {
  schema_version: 1,
  repository: "example/framework",
  environment: "qualification",
  artifact_sha256: "2".repeat(64),
  public_key_pem: publicKey.export({ type: "spki", format: "pem" }),
};

function fixture() {
  const metrics = validMetrics(commit);
  const incident = Date.parse("2026-01-07T00:00:00Z");
  Object.assign(metrics.pitr, { restore_point_ms: incident - 1000, incident_ms: incident, resumed_ms: incident + 5000 });
  return {
    schema_version: 4, purpose: "staffmatch-g6-ga-release",
    repository: policy.repository, commit, environment: policy.environment, artifact_sha256: policy.artifact_sha256,
    observed_from: "2026-01-01T00:00:00Z", observed_until: "2026-01-07T23:59:59Z",
    source_runs: Object.fromEntries(Object.keys(metrics).map((section) => [section, `synthetic/${section}`])),
    metrics,
  };
}

const options = (report, overrides) => ({
  commit, proofPassed: true, now, sourceDigests: (name) => report.metrics[name].source_sha256, ...overrides,
});
const encode = (report) => Buffer.from(JSON.stringify(report));
const verifySigned = (report, overrides) => {
  const bytes = encode(report);
  return verifyG6Evidence(bytes, sign(null, bytes, privateKey), policy, options(report, overrides));
};

test("accepts a complete synthetic signed report only after proof and raw source binding", () => {
  const report = fixture();
  assert.doesNotThrow(() => verifySigned(report));
  assert.throws(() => verifySigned(report, { proofPassed: false }), /full Lean proof/);
  assert.throws(() => verifySigned(report, { proofPassed: "true" }), /full Lean proof/);
  assert.throws(() => verifySigned(report, { sourceDigests: () => "a".repeat(64) }), /raw evidence digest/);
});

test("rejects a changed payload, truncated signature and an unrelated key", () => {
  const report = fixture();
  const bytes = encode(report);
  const signature = sign(null, bytes, privateKey);
  const changed = encode({ ...report, observed_until: "2026-01-07T00:00:00Z" });
  const other = generateKeyPairSync("ed25519").publicKey.export({ type: "spki", format: "pem" });
  assert.throws(() => verifyG6Evidence(changed, signature, policy, options(report)), /signature/);
  assert.throws(() => verifyG6Evidence(bytes, signature.subarray(0, 63), policy, options(report)), /signature/);
  assert.throws(() => verifyG6Evidence(bytes, signature, { ...policy, public_key_pem: other }, options(report)), /signature/);
});

test("binds the signature to exact candidate identity, purpose and source runs", () => {
  const report = fixture();
  for (const [field, wrong] of [
    ["commit", "3".repeat(40)], ["repository", "another/framework"],
    ["environment", "demo"], ["artifact_sha256", "4".repeat(64)],
  ]) {
    assert.throws(() => verifySigned({ ...report, [field]: wrong }), /does not match/, field);
  }
  assert.throws(() => verifySigned({ ...report, purpose: "demo" }), /version or purpose/);
  assert.throws(() => verifySigned({ ...report, schema_version: 1 }), /version or purpose/);
  assert.throws(() => verifySigned({ ...report, schema_version: 2 }), /version or purpose/);
  assert.throws(() => verifySigned({ ...report, schema_version: 3 }), /version or purpose/);
  assert.throws(() => verifySigned({ ...report, source_runs: { ...report.source_runs, load: "" } }), /source run reference/);
  assert.throws(() => verifySigned({ ...report, public_key_pem: policy.public_key_pem }), /version or purpose/);
});

test("a valid signature cannot hide an over-budget Wasm sample behind zero summaries", () => {
  const report = fixture();
  const workload = report.metrics.prerequisites.wasm.linux.timing.workloads.compliance_fuel_trap;
  workload.samples_ns[1] = 5_193_250;
  assert.throws(() => verifySigned(report), /wasm\.linux\.timing/);
});

test("a valid signature cannot turn a post-completion sanitizer failure into a pass", () => {
  const report = fixture();
  report.metrics.prerequisites.wasm.macos.fuzz.log +=
    "==123==ERROR: LeakSanitizer: detected memory leaks\n";
  assert.throws(() => verifySigned(report), /wasm\.macos\.fuzz/);
});

test("rejects signed stale, future, reversed and normalized-invalid timestamps", () => {
  const report = fixture();
  for (const changed of [
    { observed_from: "2025-12-31T23:59:59Z" },
    { observed_until: "2026-01-08T00:00:01Z" },
    { observed_until: "2025-12-31T23:59:59Z" },
    { observed_from: "2025-11-31T00:00:00Z" },
    { observed_until: "2026-01-07T23:59:59+00:00" },
  ]) assert.throws(() => verifySigned({ ...report, ...changed }), /observation window/);
  assert.throws(() => verifySigned({ ...report, observed_until: "2026-01-06T23:59:59Z" }), /PITR.*observation window/);
});

test("rejects ambiguous signed JSON and policy-provided non-Ed25519 keys", () => {
  const report = fixture();
  const bytes = encode(report);
  const duplicate = Buffer.from(`{"commit":"${"5".repeat(40)}",${bytes.toString().slice(1)}`);
  assert.throws(() => verifyG6Evidence(duplicate, sign(null, duplicate, privateKey), policy, options(report)), /duplicate keys/);
  const other = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({ type: "spki", format: "pem" });
  assert.throws(() => verifyG6Evidence(bytes, sign(null, bytes, privateKey), { ...policy, public_key_pem: other },
    options(report)), /Ed25519/);
});

test("the shell gate does not certify G6 when evidence is missing", () => {
  const result = spawnSync("bash", ["scripts/gates/verify-gate.sh", "G6"], { encoding: "utf8" });
  assert.equal(result.status, 1);
  assert.match(result.stderr, /\[NOT VERIFIED\] G6 requires separate evidence/);
  assert.doesNotMatch(result.stdout, /\[PASS\] G6/);
});
