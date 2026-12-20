import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash, generateKeyPairSync, sign } from "node:crypto";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, truncateSync, unlinkSync, writeFileSync } from "node:fs";
import { delimiter, join, resolve } from "node:path";
import { test } from "node:test";
import { maxFabricCausalRunBytes } from "../../fabric/verify-causal-run.mjs";
import {
  syntheticFabricCausal, syntheticFabricCohorts, syntheticHorizonDbSource, syntheticOneLakeScan, syntheticQualifiedLoadEvidence, validMetrics,
} from "./g6-evidence-metrics-fixture.mjs";
import { hostedLeanFixture, repository } from "./hosted-lean-fixture.mjs";
import { evidenceAdmitted, releaseAdmitted, schemaVersion, verifyG6Evidence } from "./verify-g6-evidence.mjs";

const commit = "1".repeat(40);
const now = Date.parse("2026-01-08T00:00:00Z");
const loadEvidence = syntheticQualifiedLoadEvidence("synthetic/load", Date.parse("2026-01-07T00:10:00Z"), commit);
const fabricScan = syntheticOneLakeScan(commit);
const fabricCohorts = syntheticFabricCohorts(commit);
const fabricCausal = syntheticFabricCausal(commit);
const artifact = Buffer.from("synthetic release artifact\0\n");
const artifactDigest = (bytes) => createHash("sha256").update(bytes).digest("hex");
const rawDigests = (originals) =>
  Object.fromEntries(Object.entries(originals).map(([name, bytes]) => [name, artifactDigest(bytes)]));
const evaluationFiles = { actors: "load.actors.csv", before: "load.before.json", after: "load.after.json" };
const fabricFiles = {
  inventory: "fabric.inventory.json", scan: "fabric.scan.json", cohorts: "fabric.cohorts.json", causal: "fabric.causal.json",
};
const { privateKey, publicKey } = generateKeyPairSync("ed25519");
const policy = {
  schema_version: 1,
  repository,
  environment: "qualification",
  artifact_sha256: artifactDigest(artifact),
  public_key_pem: publicKey.export({ type: "spki", format: "pem" }),
};

function fixture() {
  const metrics = validMetrics(commit);
  Object.assign(metrics.load, structuredClone(loadEvidence.metrics), {
    source_sha256: artifactDigest(loadEvidence.bytes), evaluation_sha256: rawDigests(loadEvidence.evaluations),
  });
  metrics.horizondb.source_sha256 = artifactDigest(encode(syntheticHorizonDbSource(metrics.horizondb)));
  const incident = Date.parse("2026-01-07T00:00:00Z");
  Object.assign(metrics.pitr, { restore_point_ms: incident - 1000, incident_ms: incident, resumed_ms: incident + 5000 });
  return {
    schema_version: schemaVersion, purpose: "staffmatch-g6-ga-release",
    repository: policy.repository, commit, environment: policy.environment, artifact_sha256: policy.artifact_sha256,
    observed_from: "2026-01-01T00:00:00Z", observed_until: "2026-01-07T23:59:59Z",
    source_runs: Object.fromEntries(Object.keys(metrics).map((section) => [section, `synthetic/${section}`])),
    metrics,
  };
}

const options = (report, overrides) => ({
  commit, readArtifactDigest: () => policy.artifact_sha256, proofPassed: true, now,
  readHorizonDbSource: () => encode(syntheticHorizonDbSource(report.metrics.horizondb)),
  readLoadSource: () => loadEvidence.bytes,
  readLoadEvaluations: () => loadEvidence.evaluations,
  readFabricScan: () => fabricScan,
  readFabricCohorts: () => fabricCohorts,
  readFabricCausal: () => fabricCausal,
  sourceDigests: (name) => report.metrics[name].source_sha256, ...overrides,
});
const encode = (report) => Buffer.from(JSON.stringify(report));
const verifySigned = (report, overrides) => {
  const bytes = encode(report);
  return verifyG6Evidence(bytes, sign(null, bytes, privateKey), policy, options(report, overrides));
};

test("accepts a complete synthetic signed report only after proof and raw source binding", () => {
  const report = fixture();
  const checks = verifySigned(report);
  for (const name of ["fabric_scan_matches", "fabric_cohorts_match", "fabric_causal_matches"]) {
    const { [name]: actual, ...remaining } = checks;
    assert.equal(actual, true);
    for (const invalid of [{}, { [name]: false }, { [name]: "true" }]) {
      assert.equal(evidenceAdmitted({ ...remaining, ...invalid }), false);
      assert.equal(releaseAdmitted({ ...remaining, ...invalid, hosted_lean_passed: true }), false);
    }
  }
  assert.throws(() => verifySigned(report, { proofPassed: false }), /full Lean proof/);
  assert.throws(() => verifySigned(report, { proofPassed: "true" }), /full Lean proof/);
  assert.throws(() => verifySigned(report, { readArtifactDigest: () => "a".repeat(64) }), /release artifact bytes/);
  assert.throws(() => verifySigned(report, { sourceDigests: () => "a".repeat(64) }), /raw evidence digest/);
});

test("binds every evaluation original to its exact signed digest", () => {
  const report = fixture();
  for (const [name, bytes] of Object.entries(loadEvidence.evaluations)) {
    const changed = { ...loadEvidence.evaluations, [name]: Buffer.concat([bytes, Buffer.from("\n")]) };
    assert.throws(() => verifySigned(report, { readLoadEvaluations: () => changed }), /evaluation.*digest/, name);
  }
  const { actors, before, after } = report.metrics.load.evaluation_sha256;
  for (const digests of [undefined, { actors, before }, { actors, before, after, extra: after },
    { actors, before, after: "A".repeat(64) }]) {
    report.metrics.load.evaluation_sha256 = digests;
    assert.throws(() => verifySigned(report), /metrics\.load\.evaluation_sha256/);
  }
});

test("requires the signed operator count to match the fresh verdicts", () => {
  const report = fixture();
  report.metrics.load.concurrent_operators = 501;
  assert.throws(() => verifySigned(report), /operator count/);
});

test("bounds both database observations by the signed window at microsecond precision", () => {
  const report = { ...fixture(), observed_from: "2026-01-07T00:00:00Z", observed_until: "2026-01-07T00:10:01Z" };
  const verifyWithDbTimes = (lowerOffset, upperOffset) => {
    const evaluations = { ...loadEvidence.evaluations };
    for (const [name, time, offset] of [
      ["before", report.observed_from, lowerOffset], ["after", report.observed_until, upperOffset],
    ]) {
      evaluations[name] = encode({ ...JSON.parse(evaluations[name]), observed_us: Date.parse(time) * 1_000 + offset });
    }
    report.metrics.load.evaluation_sha256 = rawDigests(evaluations);
    return verifySigned(report, { readLoadEvaluations: () => evaluations });
  };
  assert.doesNotThrow(() => verifyWithDbTimes(0, 0));
  assert.throws(() => verifyWithDbTimes(-1, 0), /evaluation.*observation window/);
  assert.throws(() => verifyWithDbTimes(0, 1), /evaluation.*observation window/);
});

test("a valid signature cannot report a batch size larger than the smallest successful batch", () => {
  const report = fixture();
  report.metrics.load.batch_items = 10_500;
  assert.throws(() => verifySigned(report), /batch_items does not match the minimum staff count in the worker logs/);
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
  for (let version = 1; version < 8; version++) {
    assert.throws(() => verifySigned({ ...report, schema_version: version }), /version or purpose/, `schema v${version}`);
  }
  const v8 = { ...fixture(), schema_version: 8 };
  delete v8.metrics.load.evaluation_sha256;
  assert.throws(() => verifySigned(v8), /version or purpose/);
  const v9 = { ...fixture(), schema_version: 9 };
  delete v9.metrics.prerequisites.fabric.scan_sha256;
  assert.throws(() => verifySigned(v9), /version or purpose/);
  const v10 = { ...fixture(), schema_version: 10 };
  delete v10.metrics.prerequisites.fabric.cohort_sha256;
  assert.throws(() => verifySigned(v10), /version or purpose/);
  const v11 = { ...fixture(), schema_version: 11 };
  delete v11.metrics.prerequisites.fabric.causal_sha256;
  assert.throws(() => verifySigned(v11), /version or purpose/);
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

test("a valid signature cannot grant admission to a public HorizonDB cluster", () => {
  const report = fixture();
  report.metrics.horizondb.network.public_access = "Enabled";
  assert.throws(() => verifySigned(report), /horizondb\.network\.public_access/);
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

function signingFixture(t, { replaceDuringProof, proofPasses, hostedOptions } = {}) {
  const base = resolve(mkdtempSync("staffmatch-g6-prepare-"));
  t.after(() => rmSync(base, { recursive: true, force: true }));
  const cwd = join(base, "candidate");
  const bin = join(base, "bin");
  const sources = join(base, "sources");
  const policyPath = join(base, "trust.json");
  const input = join(base, "observations.json");
  const artifactPath = join(base, "release.bin");
  const rawPath = (name) => join(sources, `${name}.evidence`);
  const evaluationPath = (name) => join(sources, evaluationFiles[name]);
  const fabricPath = (name) => join(sources, fabricFiles[name]);
  mkdirSync(join(cwd, "scripts"), { recursive: true });
  mkdirSync(join(cwd, "fabric"));
  mkdirSync(bin);
  mkdirSync(sources);
  cpSync(new URL("./", import.meta.url), join(cwd, "scripts/gates"), { recursive: true });
  for (const name of ["verify-onelake-scan.mjs", "verify-cohort-run.mjs", "verify-causal-run.mjs", "causal-retention-fixture.mjs"]) {
    cpSync(new URL(`../../fabric/${name}`, import.meta.url), join(cwd, "fabric", name));
  }
  if (replaceDuringProof || proofPasses !== undefined) {
    const evaluationChanged = Object.hasOwn(evaluationFiles, replaceDuringProof);
    const fabricChanged = Object.hasOwn(fabricFiles, replaceDuringProof);
    const replacedPath = evaluationChanged ? evaluationPath(replaceDuringProof) :
      fabricChanged ? fabricPath(replaceDuringProof) :
        replaceDuringProof === "artifact" ? artifactPath : replaceDuringProof && rawPath(replaceDuringProof);
    const change = evaluationChanged || fabricChanged ?
      'appendFileSync(path, "\\n")' : 'writeFileSync(path, "changed during proof verification")';
    const shellGate = join(cwd, "scripts/gates/verify-gate.sh");
    writeFileSync(shellGate, 'if [[ "$1" == G0-proof-coverage ]]; then exit 0; fi\n' + readFileSync(shellGate, "utf8"));
    writeFileSync(join(cwd, "scripts/gates/verify-lean-coverage.mjs"), `
import { appendFileSync, writeFileSync } from "node:fs";
if (process.argv.slice(2).join(" ") !== "scope --require-full" || ${proofPasses === false}) process.exit(1);
${replacedPath ? `const path = ${JSON.stringify(replacedPath)};\n${change};` : ""}
`);
  }
  writeFileSync(policyPath, encode(policy));
  writeFileSync(artifactPath, artifact);
  const git = (...args) => {
    const result = spawnSync("git", ["-c", "core.hooksPath=/dev/null", "-c", "core.excludesFile=/dev/null",
      "-c", "commit.gpgsign=false", ...args], { cwd, encoding: "utf8", timeout: 10_000 });
    assert.equal(result.status, 0, result.error ?? result.stderr);
    return result.stdout.trim();
  };
  git("init", "-q");
  git("add", ".");
  git("-c", "user.name=Test", "-c", "user.email=test@example.test", "commit", "-qm", "fixture");
  const revision = git("rev-parse", "HEAD");
  const { routes } = hostedLeanFixture(hostedOptions, revision);
  writeFileSync(join(bin, "gh"), `#!/usr/bin/env node
const args = process.argv.slice(2);
const expected = ["api", "--method", "GET", "--hostname", "github.com", "-H", "Accept: application/vnd.github+json",
  "-H", "X-GitHub-Api-Version: 2022-11-28"];
const routes = ${JSON.stringify(routes)};
const endpoint = args.at(-1);
if (!expected.every((arg, i) => args[i] === arg) || !Object.hasOwn(routes, endpoint)) process.exit(1);
const flags = args.slice(expected.length, -1);
if (flags.join(" ") !== (Array.isArray(routes[endpoint]) ? "--paginate --slurp" : "")) process.exit(1);
console.log(JSON.stringify(routes[endpoint]));
`, { mode: 0o700 });
  const current = Date.now();
  const timestamp = (offset) => new Date(current + offset).toISOString().slice(0, 19) + "Z";
  const report = fixture();
  const observations = {
    repository: policy.repository, commit: revision, artifact_sha256: policy.artifact_sha256, environment: policy.environment,
    observed_from: timestamp(-60_000), observed_until: timestamp(-1000),
    source_runs: report.source_runs, metrics: validMetrics(revision),
  };
  Object.assign(observations.metrics.pitr, {
    restore_point_ms: current - 21_000, incident_ms: current - 20_000, resumed_ms: current - 10_000,
  });
  const load = syntheticQualifiedLoadEvidence(observations.source_runs.load, current - 50_000, revision);
  Object.assign(observations.metrics.load, load.metrics);
  delete observations.metrics.load.evaluation_sha256;
  delete observations.metrics.prerequisites.fabric.scan_sha256;
  delete observations.metrics.prerequisites.fabric.cohort_sha256;
  delete observations.metrics.prerequisites.fabric.causal_sha256;
  for (const [name, bytes] of Object.entries(load.evaluations)) {
    writeFileSync(evaluationPath(name), bytes, { mode: 0o600 });
  }
  for (const [name, bytes] of Object.entries(syntheticOneLakeScan(revision))) {
    writeFileSync(fabricPath(name), bytes, { mode: 0o600 });
  }
  writeFileSync(fabricPath("cohorts"), syntheticFabricCohorts(revision, current - 45_000), { mode: 0o600 });
  writeFileSync(fabricPath("causal"), syntheticFabricCausal(revision, current - 45_000), { mode: 0o600 });
  for (const [name, section] of Object.entries(observations.metrics)) {
    delete section.source_sha256;
    writeFileSync(rawPath(name), name === "horizondb"
      ? encode(syntheticHorizonDbSource(section))
      : name === "load" ? load.bytes : Buffer.from(`synthetic ${name}\0\n`));
  }
  const run = (command, args, trust = policyPath) => {
    const result = spawnSync(command, args, {
      cwd, env: { ...process.env, PATH: `${bin}${delimiter}${process.env.PATH}`, STAFFMATCH_G6_TRUST_POLICY: trust },
      timeout: 10_000,
    });
    assert.ifError(result.error);
    return { ...result, stderr: result.stderr.toString() };
  };
  const prepare = (draft = observations, trust = policyPath) => {
    writeFileSync(input, Buffer.isBuffer(draft) ? draft : `${JSON.stringify(draft)}\n`);
    return run(process.execPath, ["scripts/gates/prepare-g6-evidence.mjs", input, sources, artifactPath], trust);
  };
  const context = {
    commit: revision, readArtifactDigest: () => artifactDigest(readFileSync(artifactPath)), proofPassed: true, now: current,
    readHorizonDbSource: () => readFileSync(rawPath("horizondb")),
    readLoadSource: () => readFileSync(rawPath("load")),
    readLoadEvaluations: () =>
      Object.fromEntries(Object.keys(evaluationFiles).map((name) => [name, readFileSync(evaluationPath(name))])),
    readFabricScan: () =>
      Object.fromEntries(["inventory", "scan"].map((name) => [name, readFileSync(fabricPath(name))])),
    readFabricCohorts: () => readFileSync(fabricPath("cohorts")),
    readFabricCausal: () => readFileSync(fabricPath("causal")),
    sourceDigests: (name) => artifactDigest(readFileSync(rawPath(name))),
  };
  const gate = (name, bytes, ...args) => {
    const reportPath = join(base, "report.json");
    const sigPath = join(base, "report.sig");
    writeFileSync(reportPath, bytes);
    writeFileSync(sigPath, sign(null, bytes, privateKey));
    return run("bash", ["scripts/gates/verify-gate.sh", name, reportPath, sigPath, sources, ...args]);
  };
  return { cwd, observations, prepare, context, rawPath, evaluationPath, fabricPath, artifactPath,
    final: (...args) => gate("G6", ...args), offline: (...args) => gate("G6-evidence", ...args) };
}

test("final G6 passes only after verifying the signed candidate on hosted main", (t) => {
  const { prepare, final, context, artifactPath } = signingFixture(t, { proofPasses: true });
  const prepared = prepare();
  assert.equal(prepared.status, 0, prepared.stderr);
  const result = final(prepared.stdout, artifactPath);
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout.toString(), new RegExp(`\\[PASS\\] G6: ${policy.repository} ${context.commit} .*ruleset 73, workflow run 19, attempt 2`));
});

test("signed evidence passes offline but cannot substitute for the hosted Lean result", (t) => {
  const { prepare, final, offline, artifactPath } = signingFixture(t, {
    proofPasses: true, hostedOptions: { proof_steps_passed: false },
  });
  const prepared = prepare();
  assert.equal(prepared.status, 0, prepared.stderr);
  const local = offline(prepared.stdout, artifactPath);
  assert.equal(local.status, 0, local.stderr);
  assert.match(local.stdout.toString(), /\[PASS\] G6-evidence:.*not release admission/);
  const result = final(prepared.stdout, artifactPath);
  assert.equal(result.status, 1);
  assert.match(result.stderr, /Lean job is missing a successful/);
  assert.doesNotMatch(result.stdout.toString(), /\[PASS\] G6:/);
});

test("a successful hosted check cannot substitute for mandatory local proof coverage", (t) => {
  const { prepare, final, artifactPath } = signingFixture(t, { proofPasses: false });
  const prepared = prepare();
  assert.equal(prepared.status, 0, prepared.stderr);
  const result = final(prepared.stdout, artifactPath);
  assert.equal(result.status, 1);
  assert.match(result.stderr, /candidate proof and implementation checks did not pass/);
  assert.doesNotMatch(result.stdout.toString(), /\[PASS\] G6:/);
});

test("prepares signable hashes for the sources, evaluation originals, and Fabric evidence without granting admission", (t) => {
  const { prepare, context, rawPath } = signingFixture(t);
  const result = prepare();
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stderr, /^\[UNSIGNED\]/);
  assert.doesNotMatch(result.stderr, /\[PASS\]/);
  const bytes = result.stdout;
  const report = JSON.parse(bytes);
  assert.deepEqual(bytes, encode(report));
  assert.equal(report.schema_version, 12);
  assert.deepEqual(report.metrics.load.evaluation_sha256, rawDigests(context.readLoadEvaluations()));
  assert.deepEqual(report.metrics.prerequisites.fabric.scan_sha256, rawDigests(context.readFabricScan()));
  assert.equal(report.metrics.prerequisites.fabric.cohort_sha256, artifactDigest(context.readFabricCohorts()));
  assert.equal(report.metrics.prerequisites.fabric.causal_sha256, artifactDigest(context.readFabricCausal()));
  const signature = sign(null, bytes, privateKey);
  assert.doesNotThrow(() => verifyG6Evidence(bytes, signature, policy, context));
  assert.throws(() => verifyG6Evidence(bytes, Buffer.alloc(64), policy, context), /signature/);
  assert.throws(() => verifyG6Evidence(bytes, signature, policy, { ...context, proofPassed: false }), /full Lean proof/);
  writeFileSync(rawPath("stamp"), "changed synthetic evidence");
  assert.throws(() => verifyG6Evidence(bytes, signature, policy, context), /stamp raw evidence digest/);
});

test("does not prepare payloads for stale or failing observations, ambiguous claims, or missing originals", (t) => {
  const { observations, prepare, rawPath, context } = signingFixture(t);
  const bad = (draft, diagnostic) => {
    const result = prepare(draft);
    assert.equal(result.status, 1);
    assert.equal(result.stdout.length, 0);
    assert.match(result.stderr, diagnostic);
  };
  bad({ ...observations, commit }, /does not match the candidate/);
  bad({ ...observations, artifact_sha256: "4".repeat(64) }, /does not match the candidate/);
  bad({ ...observations, observed_from: "2000-01-01T00:00:00Z" }, /observation window/);
  bad(Buffer.from(`{"repository":"wrong",${JSON.stringify(observations).slice(1)}`), /without duplicate keys/);
  const badMetrics = structuredClone(observations);
  badMetrics.metrics.coverage.source_sha256 = "a".repeat(64);
  bad(badMetrics, /without a supplied source digest/);
  const suppliedEvaluations = structuredClone(observations);
  suppliedEvaluations.metrics.load.evaluation_sha256 = validMetrics(commit).load.evaluation_sha256;
  bad(suppliedEvaluations, /must not supply evaluation_sha256/);
  const suppliedFabricScan = structuredClone(observations);
  suppliedFabricScan.metrics.prerequisites.fabric.scan_sha256 = rawDigests(context.readFabricScan());
  bad(suppliedFabricScan, /prerequisites\.fabric.*supplied scan_sha256/);
  const suppliedFabricCohorts = structuredClone(observations);
  suppliedFabricCohorts.metrics.prerequisites.fabric.cohort_sha256 = artifactDigest(context.readFabricCohorts());
  bad(suppliedFabricCohorts, /prerequisites\.fabric.*must not supply cohort_sha256/);
  const suppliedFabricCausal = structuredClone(observations);
  suppliedFabricCausal.metrics.prerequisites.fabric.causal_sha256 = artifactDigest(context.readFabricCausal());
  bad(suppliedFabricCausal, /prerequisites\.fabric.*must not supply causal_sha256/);
  const failed = structuredClone(observations);
  failed.metrics.prerequisites.wasm.macos.fuzz.exit_code = 1;
  bad(failed, /wasm\.macos\.fuzz/);
  const publicCluster = structuredClone(observations);
  publicCluster.metrics.horizondb.network.public_access = "Enabled";
  bad(publicCluster, /horizondb\.network\.public_access/);
  truncateSync(rawPath("horizondb"), 16 * 1024 ** 2 + 1);
  bad(observations, /horizondb raw evidence: expected a bounded regular file/);
  unlinkSync(rawPath("horizondb"));
  bad(observations, /horizondb raw evidence: ENOENT/);
});

test("preparation still requires the unmodified candidate and external trust policy", (t) => {
  const { cwd, prepare } = signingFixture(t);
  const inside = join(cwd, "scripts/gates/verify-g6-evidence.test.mjs");
  const untrusted = prepare(undefined, inside);
  assert.equal(untrusted.status, 1);
  assert.equal(untrusted.stdout.length, 0);
  assert.match(untrusted.stderr, /outside the candidate checkout/);
  writeFileSync(inside, "dirty candidate\n");
  const dirty = prepare();
  assert.equal(dirty.status, 1);
  assert.equal(dirty.stdout.length, 0);
  assert.match(dirty.stderr, /clean candidate checkout/);
});

test("requires the exact shipped artifact even when the report and signature are valid", (t) => {
  const { prepare, final, artifactPath } = signingFixture(t);
  const { status, stdout: payload, stderr } = prepare();
  assert.equal(status, 0, stderr);
  const missing = final(payload);
  assert.equal(missing.status, 1);
  assert.match(missing.stderr, /\[NOT VERIFIED\].*release artifact/);
  const notFound = final(payload, `${artifactPath}.missing`);
  assert.equal(notFound.status, 1);
  assert.match(notFound.stderr, /G6 release artifact: ENOENT/);
  const alias = `${artifactPath}.link`;
  symlinkSync(artifactPath, alias);
  const symlink = final(payload, alias);
  assert.equal(symlink.status, 1);
  assert.match(symlink.stderr, /G6 release artifact: ELOOP/);

  writeFileSync(artifactPath, Buffer.from("another release artifact\0\n"));
  for (const result of [prepare(), final(payload, artifactPath)]) {
    assert.equal(result.status, 1);
    assert.equal(result.stdout.length, 0);
    assert.match(result.stderr, /release artifact bytes do not match the trusted SHA-256/);
  }
});

test("checks the artifact again after the proof and coverage commands", (t) => {
  const { prepare, final, artifactPath } = signingFixture(t, { replaceDuringProof: "artifact" });
  const { status, stdout: payload, stderr } = prepare();
  assert.equal(status, 0, stderr);
  const result = final(payload, artifactPath);
  assert.equal(result.status, 1);
  assert.doesNotMatch(result.stdout.toString(), /\[PASS\] G6/);
  assert.match(result.stderr, /release artifact bytes do not match the trusted SHA-256/);
});

test("rejects contradictory ARM originals during preparation and even with a valid signature over their digest", (t) => {
  const { prepare, final, observations, artifactPath, rawPath } = signingFixture(t);
  const prepared = prepare();
  assert.equal(prepared.status, 0, prepared.stderr);
  const source = syntheticHorizonDbSource(observations.metrics.horizondb);
  source.cluster.properties.network.publicAccess = "Enabled";
  const bytes = encode(source);
  writeFileSync(rawPath("horizondb"), bytes);

  const report = JSON.parse(prepared.stdout);
  report.metrics.horizondb.source_sha256 = artifactDigest(bytes);
  for (const result of [prepare(), final(encode(report), artifactPath)]) {
    assert.equal(result.status, 1);
    assert.equal(result.stdout.length, 0);
    assert.match(result.stderr, /G6 HorizonDB source:.*publicAccess/);
  }
});

test("rejects source bytes replaced while the proof runs", (t) => {
  const { prepare, final, artifactPath } = signingFixture(t, { replaceDuringProof: "load" });
  const prepared = prepare();
  assert.equal(prepared.status, 0, prepared.stderr);
  const result = final(prepared.stdout, artifactPath);
  assert.equal(result.status, 1);
  assert.doesNotMatch(result.stdout.toString(), /\[PASS\] G6/);
  assert.match(result.stderr, /load raw evidence digest does not match/);
});

test("checks exact evaluation observations again after the proof", (t) => {
  const { prepare, final, artifactPath } = signingFixture(t, { replaceDuringProof: "before" });
  const prepared = prepare();
  assert.equal(prepared.status, 0, prepared.stderr);
  const result = final(prepared.stdout, artifactPath);
  assert.equal(result.status, 1);
  assert.doesNotMatch(result.stdout.toString(), /\[PASS\] G6/);
  assert.match(result.stderr, /load evaluation before raw evidence digest does not match/);
});

test("requires the evaluation originals for both preparation and signed admission", (t) => {
  const { prepare, final, artifactPath, evaluationPath } = signingFixture(t, { proofPasses: true });
  const prepared = prepare();
  assert.equal(prepared.status, 0, prepared.stderr);
  unlinkSync(evaluationPath("actors"));
  for (const result of [prepare(), final(prepared.stdout, artifactPath)]) {
    assert.equal(result.status, 1);
    assert.equal(result.stdout.length, 0);
    assert.match(result.stderr, /load evaluation actors raw evidence: ENOENT/);
  }
});

test("rejects a byte change in either signed Fabric original, including during proof", (t) => {
  const { prepare, final, artifactPath, fabricPath, context } = signingFixture(t, { replaceDuringProof: "scan" });
  const prepared = prepare();
  assert.equal(prepared.status, 0, prepared.stderr);
  for (const [name, original] of Object.entries(context.readFabricScan())) {
    writeFileSync(fabricPath(name), Buffer.concat([original, Buffer.from("\n")]));
    const result = final(prepared.stdout, artifactPath);
    assert.equal(result.status, 1);
    assert.equal(result.stdout.length, 0);
    assert.match(result.stderr, new RegExp(`G6 Fabric ${name} raw evidence digest does not match`));
    writeFileSync(fabricPath(name), original);
  }
  const afterProof = final(prepared.stdout, artifactPath);
  assert.equal(afterProof.status, 1);
  assert.doesNotMatch(afterProof.stdout.toString(), /\[PASS\] G6/);
  assert.match(afterProof.stderr, /G6 Fabric scan raw evidence digest does not match/);
});

test("preparation and a valid signature reject a consistent Fabric scan for the wrong candidate or partition count", (t) => {
  const { prepare, final, artifactPath, fabricPath, context } = signingFixture(t, { proofPasses: true });
  const prepared = prepare();
  assert.equal(prepared.status, 0, prepared.stderr);
  for (const [description, originals] of [
    ["candidate", syntheticOneLakeScan("2".repeat(40))],
    ["partition count", syntheticOneLakeScan(context.commit, 2)],
  ]) {
    for (const [name, bytes] of Object.entries(originals)) writeFileSync(fabricPath(name), bytes);
    const report = JSON.parse(prepared.stdout);
    report.metrics.prerequisites.fabric.scan_sha256 = rawDigests(originals);
    for (const result of [prepare(), final(encode(report), artifactPath)]) {
      assert.equal(result.status, 1, description);
      assert.equal(result.stdout.length, 0, description);
      assert.match(result.stderr, /G6 Fabric scan must match the signed candidate and partition counts/, description);
    }
  }
});

test("requires every Fabric original for both preparation and signed admission", (t) => {
  const { prepare, final, artifactPath, fabricPath, context } = signingFixture(t, { proofPasses: true });
  const prepared = prepare();
  assert.equal(prepared.status, 0, prepared.stderr);
  const originals = { ...context.readFabricScan(), cohorts: context.readFabricCohorts(), causal: context.readFabricCausal() };
  for (const [name, original] of Object.entries(originals)) {
    unlinkSync(fabricPath(name));
    for (const result of [prepare(), final(prepared.stdout, artifactPath)]) {
      assert.equal(result.status, 1);
      assert.equal(result.stdout.length, 0);
      assert.match(result.stderr, new RegExp(`G6 Fabric ${name} raw evidence: ENOENT`));
    }
    writeFileSync(fabricPath(name), original);
  }
  truncateSync(fabricPath("causal"), maxFabricCausalRunBytes + 1);
  for (const result of [prepare(), final(prepared.stdout, artifactPath)]) {
    assert.equal(result.status, 1);
    assert.equal(result.stdout.length, 0);
    assert.match(result.stderr, /G6 Fabric causal raw evidence: expected a bounded regular file/);
  }
});

for (const name of ["cohorts", "causal"]) {
  test(`rejects Fabric ${name} bytes changed before verification or during proof`, (t) => {
    const { prepare, final, artifactPath, fabricPath } = signingFixture(t, { replaceDuringProof: name });
    const prepared = prepare();
    assert.equal(prepared.status, 0, prepared.stderr);
    const original = readFileSync(fabricPath(name));
    writeFileSync(fabricPath(name), Buffer.concat([original, Buffer.from("\n")]));
    const beforeProof = final(prepared.stdout, artifactPath);
    writeFileSync(fabricPath(name), original);
    const afterProof = final(prepared.stdout, artifactPath);
    for (const result of [beforeProof, afterProof]) {
      assert.equal(result.status, 1);
      assert.equal(result.stdout.length, 0);
      assert.match(result.stderr, new RegExp(`G6 Fabric ${name} raw evidence digest does not match`));
    }
  });
}

test("preparation and a valid signature reject wrongly scoped, timed, or unsuppressed cohorts", (t) => {
  const { prepare, final, observations, artifactPath, fabricPath, context } = signingFixture(t, { proofPasses: true });
  const prepared = prepare();
  assert.equal(prepared.status, 0, prepared.stderr);
  const inWindow = context.now - 45_000;
  const otherLocation = "00000000-0000-0000-0000-000000000091";
  const unsuppressed = JSON.parse(syntheticFabricCohorts(context.commit, inWindow));
  unsuppressed.cases.find(({ dax }) => dax.values === null).dax.values = [0, 0, 0, 0];
  const scopeDiagnostic = /Fabric cohorts: .*differs from the scanned subject/;
  const windowDiagnostic = /Fabric cohorts: .*outside the observation window/;
  for (const [description, bytes, diagnostic] of [
    ["candidate", syntheticFabricCohorts(commit, inWindow), scopeDiagnostic],
    ["workspace", syntheticFabricCohorts(context.commit, inWindow, { workspaceId: otherLocation }), scopeDiagnostic],
    ["lakehouse", syntheticFabricCohorts(context.commit, inWindow, { lakehouseId: otherLocation }), scopeDiagnostic],
    ["before window", syntheticFabricCohorts(context.commit, Date.parse(observations.observed_from) - 60_000), windowDiagnostic],
    ["after window", syntheticFabricCohorts(context.commit, Date.parse(observations.observed_until) + 60_000), windowDiagnostic],
    ["unsuppressed", encode(unsuppressed), /Fabric cohorts: .*returned a value for a blocked control/],
  ]) {
    writeFileSync(fabricPath("cohorts"), bytes);
    const report = JSON.parse(prepared.stdout);
    report.metrics.prerequisites.fabric.cohort_sha256 = artifactDigest(bytes);
    for (const result of [prepare(), final(encode(report), artifactPath)]) {
      assert.equal(result.status, 1, description);
      assert.equal(result.stdout.length, 0, description);
      assert.match(result.stderr, diagnostic, description);
    }
  }
});

test("preparation and a valid signature reject wrong causal outcomes or a receipt outside the verified scope", (t) => {
  const { prepare, final, observations, artifactPath, fabricPath, context } = signingFixture(t, { proofPasses: true });
  const prepared = prepare();
  assert.equal(prepared.status, 0, prepared.stderr);
  const inWindow = context.now - 45_000;
  const otherLocation = "00000000-0000-0000-0000-000000000091";
  const wrongEffect = JSON.parse(context.readFabricCausal());
  wrongEffect.cases[0].effects[0].significant = !wrongEffect.cases[0].effects[0].significant;
  const scopeDiagnostic = /Fabric causal: .*differs from the cohort run/;
  const windowDiagnostic = /Fabric causal: .*outside the observation window/;
  for (const [description, bytes, diagnostic] of [
    ["candidate", syntheticFabricCausal(commit, inWindow), scopeDiagnostic],
    ...["workspaceId", "lakehouseId", "semanticModelId", "dataAgentId"].map((field) =>
      [field, syntheticFabricCausal(context.commit, inWindow, { [field]: otherLocation }), scopeDiagnostic]),
    ["before window", syntheticFabricCausal(context.commit, Date.parse(observations.observed_from) - 1), windowDiagnostic],
    ["after window", syntheticFabricCausal(context.commit, Date.parse(observations.observed_until) + 1), windowDiagnostic],
    ["wrong significance", encode(wrongEffect), /Fabric causal: .*effect or significance differs from the reference/],
  ]) {
    writeFileSync(fabricPath("causal"), bytes);
    const report = JSON.parse(prepared.stdout);
    report.metrics.prerequisites.fabric.causal_sha256 = artifactDigest(bytes);
    for (const result of [prepare(), final(encode(report), artifactPath)]) {
      assert.equal(result.status, 1, description);
      assert.equal(result.stdout.length, 0, description);
      assert.match(result.stderr, diagnostic, description);
    }
  }

  const scope = { semanticModelId: otherLocation, dataAgentId: "00000000-0000-0000-0000-000000000092" };
  writeFileSync(fabricPath("cohorts"), encode({ ...JSON.parse(context.readFabricCohorts()), ...scope }));
  writeFileSync(fabricPath("causal"), syntheticFabricCausal(context.commit, inWindow, scope));
  const sameScope = prepare();
  assert.equal(sameScope.status, 0, sameScope.stderr);
  const result = final(sameScope.stdout, artifactPath);
  assert.equal(result.status, 0, result.stderr);
});

test("preparation and a valid signature reject asserted counts that disagree with verified Fabric receipts", (t) => {
  const { prepare, final, observations, artifactPath } = signingFixture(t, { proofPasses: true });
  const prepared = prepare();
  assert.equal(prepared.status, 0, prepared.stderr);
  const cohortDiagnostic = /G6 Fabric cohorts must match the signed small-cohort and isolation counts/;
  const causalDiagnostic = /G6 Fabric causal evidence must match the signed live causal count/;
  for (const [name, delta, diagnostic] of [
    ["small_cohort_checks", 1, cohortDiagnostic], ["isolation_checks", -1, cohortDiagnostic],
    ["live_causal_checks", -1, causalDiagnostic], ["live_causal_checks", 1, causalDiagnostic],
  ]) {
    const draft = structuredClone(observations);
    const report = JSON.parse(prepared.stdout);
    const measured = report.metrics.prerequisites.fabric[name].total;
    for (const input of [draft, report]) {
      input.metrics.prerequisites.fabric[name] = { passed: measured + delta, total: measured + delta };
    }
    for (const result of [prepare(draft), final(encode(report), artifactPath)]) {
      assert.equal(result.status, 1, name);
      assert.equal(result.stdout.length, 0, name);
      assert.match(result.stderr, diagnostic, name);
    }
  }
});

test("a valid signature cannot place a batch outside the verified common operator window", () => {
  const report = fixture();
  const source = JSON.parse(loadEvidence.bytes);
  const firstBatch = /STAFFMATCH_BATCH_OK start_ms=(\d+)/.exec(source.engines[0].worker_log);
  assert.ok(firstBatch);
  source.engines[0].worker_log = source.engines[0].worker_log.replace(
    /STAFFMATCH_ACTOR_END actor=000 at_ms=\d+/, `STAFFMATCH_ACTOR_END actor=000 at_ms=${firstBatch[1]}`);
  const raw = encode(source);
  report.metrics.load.source_sha256 = artifactDigest(raw);
  assert.throws(() => verifySigned(report, { readLoadSource: () => raw }), /batch attempts must lie inside the common actor window/);
});

test("preparation and a valid signature reject rehashed pre-existing or replayed verdicts", (t) => {
  const { prepare, final, artifactPath, evaluationPath, context, rawPath } = signingFixture(t, { proofPasses: true });
  const prepared = prepare();
  assert.equal(prepared.status, 0, prepared.stderr);
  const { before, after } = context.readLoadEvaluations();
  const load = context.readLoadSource();
  const first = JSON.parse(after).actors[0].evaluation;
  const replayed = { ...first, recorded_us: JSON.parse(before).observed_us - 1 };
  for (const [name, original, replacement, diagnostic, adjustReceipt] of [
    ["before", before, first, /evaluation already existed before the run/],
    ["after", after, { ...first, recorded_us: first.recorded_us + 1 }, /workload receipt differs from stored verdict/],
    ["after", after, replayed, /verdict falls outside the database observation interval/, true],
  ]) {
    const observation = JSON.parse(original);
    observation.actors[0].evaluation = replacement;
    const rehashed = encode(observation);
    writeFileSync(evaluationPath(name), rehashed);
    const report = JSON.parse(prepared.stdout);
    report.metrics.load.evaluation_sha256[name] = artifactDigest(rehashed);
    if (adjustReceipt) {
      const source = JSON.parse(load);
      source.engines[0].worker_log = source.engines[0].worker_log.replace(
        `recorded_us=${first.recorded_us}`, `recorded_us=${replacement.recorded_us}`);
      const rehashedLoad = encode(source);
      writeFileSync(rawPath("load"), rehashedLoad);
      report.metrics.load.source_sha256 = artifactDigest(rehashedLoad);
    }
    for (const result of [prepare(), final(encode(report), artifactPath)]) {
      assert.equal(result.status, 1);
      assert.equal(result.stdout.length, 0);
      assert.match(result.stderr, diagnostic);
    }
    writeFileSync(evaluationPath(name), original);
    if (adjustReceipt) writeFileSync(rawPath("load"), load);
  }
});

test("preparation and a valid signature cannot hide a failure recorded by an engine", (t) => {
  const { prepare, final, artifactPath, rawPath } = signingFixture(t, { proofPasses: true });
  const original = prepare();
  assert.equal(original.status, 0, original.stderr);
  const source = JSON.parse(readFileSync(rawPath("load")));
  source.engines[0].csv = source.engines[0].csv.replace(",staffmatch-evaluate,true", ",staffmatch-evaluate,false");
  const raw = encode(source);
  writeFileSync(rawPath("load"), raw);
  const report = JSON.parse(original.stdout);
  report.metrics.load.source_sha256 = artifactDigest(raw);
  for (const result of [prepare(), final(encode(report), artifactPath)]) {
    assert.equal(result.status, 1);
    assert.match(result.stderr, /G6 load source: errors does not match the raw engine samples/);
    assert.equal(result.stdout.length, 0);
  }
});
