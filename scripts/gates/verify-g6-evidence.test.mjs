import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash, generateKeyPairSync, sign } from "node:crypto";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, truncateSync, unlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { test } from "node:test";
import { syntheticHorizonDbSource, syntheticLoadEvidence, validMetrics } from "./g6-evidence-metrics-fixture.mjs";
import { hostedLeanFixture, repository } from "./hosted-lean-fixture.mjs";
import { schemaVersion, verifyG6Evidence } from "./verify-g6-evidence.mjs";

const commit = "1".repeat(40);
const now = Date.parse("2026-01-08T00:00:00Z");
const loadEvidence = syntheticLoadEvidence("synthetic/load", Date.parse("2026-01-07T00:10:00Z"));
const artifact = Buffer.from("synthetic release artifact\0\n");
const artifactDigest = (bytes) => createHash("sha256").update(bytes).digest("hex");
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
  Object.assign(metrics.load, structuredClone(loadEvidence.metrics), { source_sha256: artifactDigest(loadEvidence.bytes) });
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
  sourceDigests: (name) => report.metrics[name].source_sha256, ...overrides,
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
  assert.throws(() => verifySigned(report, { readArtifactDigest: () => "a".repeat(64) }), /release artifact bytes/);
  assert.throws(() => verifySigned(report, { sourceDigests: () => "a".repeat(64) }), /raw evidence digest/);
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
  assert.throws(() => verifySigned({ ...report, schema_version: 1 }), /version or purpose/);
  assert.throws(() => verifySigned({ ...report, schema_version: 2 }), /version or purpose/);
  assert.throws(() => verifySigned({ ...report, schema_version: 3 }), /version or purpose/);
  assert.throws(() => verifySigned({ ...report, schema_version: 4 }), /version or purpose/);
  assert.throws(() => verifySigned({ ...report, schema_version: 5 }), /version or purpose/);
  assert.throws(() => verifySigned({ ...report, schema_version: 6 }), /version or purpose/);
  assert.throws(() => verifySigned({ ...report, schema_version: 7 }), /version or purpose/);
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
  const base = mkdtempSync(join(tmpdir(), "staffmatch-g6-prepare-"));
  t.after(() => rmSync(base, { recursive: true, force: true }));
  const cwd = join(base, "candidate");
  const bin = join(base, "bin");
  const sources = join(base, "sources");
  const policyPath = join(base, "trust.json");
  const input = join(base, "observations.json");
  const artifactPath = join(base, "release.bin");
  const rawPath = (name) => join(sources, `${name}.evidence`);
  mkdirSync(join(cwd, "scripts"), { recursive: true });
  mkdirSync(bin);
  mkdirSync(sources);
  cpSync(new URL("./", import.meta.url), join(cwd, "scripts/gates"), { recursive: true });
  if (replaceDuringProof || proofPasses !== undefined) {
    const replacedPath = replaceDuringProof === "artifact" ? artifactPath : replaceDuringProof && rawPath(replaceDuringProof);
    const shellGate = join(cwd, "scripts/gates/verify-gate.sh");
    writeFileSync(shellGate, 'if [[ "$1" == G0-proof-coverage ]]; then exit 0; fi\n' + readFileSync(shellGate, "utf8"));
    writeFileSync(join(cwd, "scripts/gates/verify-lean-coverage.mjs"), `
import { writeFileSync } from "node:fs";
if (process.argv.slice(2).join(" ") !== "scope --require-full" || ${proofPasses === false}) process.exit(1);
${replacedPath ? `writeFileSync(${JSON.stringify(replacedPath)}, "changed during proof verification");` : ""}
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
  const load = syntheticLoadEvidence(observations.source_runs.load, current - 50_000);
  Object.assign(observations.metrics.load, load.metrics);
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
    sourceDigests: (name) => artifactDigest(readFileSync(rawPath(name))),
  };
  const gate = (name, bytes, ...args) => {
    const reportPath = join(base, "report.json");
    const sigPath = join(base, "report.sig");
    writeFileSync(reportPath, bytes);
    writeFileSync(sigPath, sign(null, bytes, privateKey));
    return run("bash", ["scripts/gates/verify-gate.sh", name, reportPath, sigPath, sources, ...args]);
  };
  return { cwd, observations, prepare, context, rawPath, artifactPath,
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

test("prepares exact signable bytes with hashes of all six original files without granting admission", (t) => {
  const { prepare, context, rawPath } = signingFixture(t);
  const result = prepare();
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stderr, /^\[UNSIGNED\]/);
  assert.doesNotMatch(result.stderr, /\[PASS\]/);
  const bytes = result.stdout;
  assert.deepEqual(bytes, encode(JSON.parse(bytes)));
  const signature = sign(null, bytes, privateKey);
  assert.doesNotThrow(() => verifyG6Evidence(bytes, signature, policy, context));
  assert.throws(() => verifyG6Evidence(bytes, Buffer.alloc(64), policy, context), /signature/);
  assert.throws(() => verifyG6Evidence(bytes, signature, policy, { ...context, proofPassed: false }), /full Lean proof/);
  writeFileSync(rawPath("stamp"), "changed synthetic evidence");
  assert.throws(() => verifyG6Evidence(bytes, signature, policy, context), /stamp raw evidence digest/);
});

test("does not prepare payloads for stale or failing observations, ambiguous claims, or missing originals", (t) => {
  const { observations, prepare, rawPath } = signingFixture(t);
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
