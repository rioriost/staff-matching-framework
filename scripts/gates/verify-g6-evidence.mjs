import { spawnSync } from "node:child_process";
import { createHash, createPublicKey, verify } from "node:crypto";
import { realpathSync } from "node:fs";
import { isAbsolute, join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import { maxFabricCausalRunBytes, verifyFabricCausalRun } from "../../fabric/verify-causal-run.mjs";
import { maxFabricCohortRunBytes, verifyFabricCohortRun } from "../../fabric/verify-cohort-run.mjs";
import { maxOneLakeScanBytes, verifyOneLakeScan } from "../../fabric/verify-onelake-scan.mjs";
import { maxActorFixtureBytes } from "./audit-g6-load.mjs";
import { verifyG6Metrics } from "./g6-evidence-metrics.mjs";
import { readBounded, readRegular } from "./read-regular-file.mjs";
import { maxEvaluationObservationBytes, verifyFreshLoadEvaluations } from "./verify-g6-evaluations.mjs";
import { maxHorizonDbSourceBytes, verifyHorizonDbSource } from "./verify-horizondb-source.mjs";
import { verifyHostedLean } from "./verify-hosted-lean.mjs";
import { maxLoadSourceBytes, verifyLoadSource } from "./verify-load-source.mjs";

const root = fileURLToPath(new URL("../../", import.meta.url));
const purpose = "staffmatch-g6-ga-release";
export const schemaVersion = 12;
const maxAgeMs = 7 * 24 * 60 * 60 * 1000;
const maxG6ReportBytes = 64 * 1024 ** 2;
const maxG6ArtifactBytes = 4 * 1024 ** 3;
const requiredReports = ["coverage", "load", "stamp", "pitr", "horizondb", "prerequisites"];
const observationKeys = [
  "repository", "commit", "artifact_sha256", "environment", "observed_from", "observed_until", "source_runs", "metrics",
];
const admissionChecks = ["signature_valid", "subject_matches", "artifact_matches", "fresh", "proof_passed",
  "horizondb_source_matches", "load_source_matches", "load_evaluations_match", "fabric_scan_matches", "fabric_cohorts_match",
  "fabric_causal_matches", ...requiredReports];
const commitPattern = /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/;
const digestPattern = /^(?!0+$)[0-9a-f]{64}$/;
const textDecoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

function requireCheck(condition, message) {
  if (!condition) throw new Error(message);
}

function exactKeys(value, keys) {
  return value !== null && typeof value === "object" && !Array.isArray(value) &&
    Object.keys(value).length === keys.length && keys.every((key) => Object.hasOwn(value, key));
}

function parseJson(bytes, label) {
  try {
    return JSON.parse(textDecoder.decode(bytes));
  } catch {
    throw new Error(`${label}: invalid UTF-8 JSON`);
  }
}

function parseTime(value) {
  if (typeof value !== "string" || !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/.test(value)) return NaN;
  const parsed = Date.parse(value);
  return Number.isFinite(parsed) && new Date(parsed).toISOString().replace(".000Z", "Z") === value ? parsed : NaN;
}

function trustKey(policy) {
  requireCheck(exactKeys(policy, ["schema_version", "repository", "environment", "artifact_sha256", "public_key_pem"]) &&
    policy.schema_version === 1 &&
    typeof policy.repository === "string" && /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(policy.repository) &&
    typeof policy.environment === "string" && /^[a-z0-9][a-z0-9-]{0,62}$/.test(policy.environment) &&
    typeof policy.artifact_sha256 === "string" && digestPattern.test(policy.artifact_sha256) &&
    typeof policy.public_key_pem === "string" && policy.public_key_pem.startsWith("-----BEGIN PUBLIC KEY-----\n"),
  "Invalid G6 trust policy");
  let key;
  try {
    key = createPublicKey(policy.public_key_pem);
  } catch {
    throw new Error("Invalid G6 trust public key");
  }
  requireCheck(key.asymmetricKeyType === "ed25519", "G6 requires a trusted Ed25519 public key");
  return key;
}

export function evidenceAdmitted(checks) {
  return admissionChecks.every((name) => Object.hasOwn(checks, name) && checks[name] === true);
}

export function releaseAdmitted(checks) {
  return evidenceAdmitted(checks) && Object.hasOwn(checks, "hosted_lean_passed") && checks.hosted_lean_passed === true;
}

export function windowAllowed({ start_ms, end_ms, now_ms }) {
  return [start_ms, end_ms, now_ms].every((value) => Number.isSafeInteger(value) && value >= 0) &&
    start_ms <= end_ms && end_ms <= now_ms && now_ms - start_ms <= maxAgeMs;
}

export function drillInWindow({ start_ms, incident_ms, resumed_ms, end_ms }) {
  return start_ms <= incident_ms && incident_ms <= resumed_ms && resumed_ms <= end_ms;
}

export function loadEvaluationScopeMatches({ start_ms, end_ms, before_us, after_us, new_evaluations, concurrent_operators }) {
  return concurrent_operators === new_evaluations &&
    start_ms * 1000 <= before_us && before_us < after_us && after_us <= end_ms * 1000;
}

export function fabricScanMatches({ commit, scan_commit, partitions_total, partitions_scanned, observed_partitions }) {
  return commit === scan_commit && observed_partitions > 0 &&
    partitions_total === observed_partitions && partitions_scanned === observed_partitions;
}

export function fabricCohortsMatch({ small_cohort_checks, isolation_checks, observed_small_cohort, observed_isolation }) {
  const matches = ({ passed, total }, observed) => observed > 0 && passed === observed && total === observed;
  return matches(small_cohort_checks, observed_small_cohort) && matches(isolation_checks, observed_isolation);
}

export function fabricCausalMatches({ live_causal_checks: { passed, total }, observed_causal }) {
  return Number.isSafeInteger(observed_causal) && observed_causal > 0 &&
    passed === observed_causal && total === observed_causal;
}

function evaluationDigests(evaluations) {
  return Object.fromEntries(["actors", "before", "after"].map((name) => [name, sha256(evaluations[name])]));
}

function fabricScanDigests({ inventory, scan }) {
  return { inventory: sha256(inventory), scan: sha256(scan) };
}

function verifyObservations(evidence, policy, {
  commit, readArtifactDigest, readHorizonDbSource, readLoadSource, readLoadEvaluations, readFabricScan, readFabricCohorts,
  readFabricCausal, sourceDigests, now,
}) {
  requireCheck(typeof commit === "string" && commitPattern.test(commit), "Invalid candidate commit");
  const subject_matches = evidence.commit === commit && evidence.repository === policy.repository &&
    evidence.environment === policy.environment && evidence.artifact_sha256 === policy.artifact_sha256;
  requireCheck(subject_matches, "G6 evidence does not match the candidate commit, repository, artifact, or environment");
  const start = parseTime(evidence.observed_from);
  const end = parseTime(evidence.observed_until);
  const fresh = windowAllowed({ start_ms: start, end_ms: end, now_ms: now });
  requireCheck(fresh, "G6 evidence must cover a valid observation window within the last seven days");
  requireCheck(exactKeys(evidence.source_runs, requiredReports) && requiredReports.every((name) =>
    typeof evidence.source_runs[name] === "string" && /^[A-Za-z0-9][A-Za-z0-9_.:/-]{0,199}$/.test(evidence.source_runs[name])),
  "G6 evidence requires a source run reference for every report");
  verifyG6Metrics(evidence.metrics, commit);
  const { incident_ms, resumed_ms } = evidence.metrics.pitr;
  requireCheck(drillInWindow({ start_ms: start, incident_ms, resumed_ms, end_ms: end }),
    "G6 PITR incident and resumption must be in the signed observation window");
  const artifact_matches = readArtifactDigest() === policy.artifact_sha256;
  requireCheck(artifact_matches, "G6 release artifact bytes do not match the trusted SHA-256");
  const horizonDbSource = readHorizonDbSource();
  const loadSource = readLoadSource();
  const parsedSources = { horizondb: horizonDbSource, load: loadSource };
  for (const name of requiredReports) {
    const observedDigest = Object.hasOwn(parsedSources, name) ? sha256(parsedSources[name]) : sourceDigests(name);
    requireCheck(evidence.metrics[name].source_sha256 === observedDigest,
      `G6 ${name} raw evidence digest does not match the signed report`);
  }
  verifyHorizonDbSource(horizonDbSource, evidence.metrics.horizondb);
  const { load } = evidence.metrics;
  verifyLoadSource(loadSource, { load, sourceRun: evidence.source_runs.load, start, end });
  const evaluations = readLoadEvaluations();
  for (const [name, digest] of Object.entries(evaluationDigests(evaluations))) {
    requireCheck(digest === load.evaluation_sha256[name],
      `G6 load evaluation ${name} raw evidence digest does not match the signed report`);
  }
  const verdicts = verifyFreshLoadEvaluations(commit, evaluations.actors, loadSource, evaluations.before, evaluations.after);
  const load_evaluations_match = loadEvaluationScopeMatches({ ...verdicts, start_ms: start, end_ms: end,
    concurrent_operators: load.concurrent_operators });
  requireCheck(load_evaluations_match, "G6 load evaluation observations must match the signed operator count and observation window");
  const rawFabric = readFabricScan();
  const fabric = evidence.metrics.prerequisites.fabric;
  for (const [name, digest] of Object.entries(fabricScanDigests(rawFabric))) {
    requireCheck(digest === fabric.scan_sha256[name], `G6 Fabric ${name} raw evidence digest does not match the signed report`);
  }
  const measured = verifyOneLakeScan(rawFabric.inventory, rawFabric.scan);
  const fabric_scan_matches = fabricScanMatches({
    ...fabric, commit, scan_commit: measured.candidateRevision, observed_partitions: measured.partitions,
  });
  requireCheck(fabric_scan_matches, "G6 Fabric scan must match the signed candidate and partition counts");
  const rawCohorts = readFabricCohorts();
  requireCheck(sha256(rawCohorts) === fabric.cohort_sha256,
    "G6 Fabric cohorts raw evidence digest does not match the signed report");
  const fabricScope = {
    candidateRevision: commit, workspaceId: measured.workspaceId, lakehouseId: measured.lakehouseId,
    startMs: start, endMs: end,
  };
  const { smallCohort, isolation, semanticModelId, dataAgentId } = verifyFabricCohortRun(rawCohorts, fabricScope);
  const fabric_cohorts_match = fabricCohortsMatch({ ...fabric, observed_small_cohort: smallCohort, observed_isolation: isolation });
  requireCheck(fabric_cohorts_match, "G6 Fabric cohorts must match the signed small-cohort and isolation counts");
  const rawCausal = readFabricCausal();
  requireCheck(sha256(rawCausal) === fabric.causal_sha256,
    "G6 Fabric causal raw evidence digest does not match the signed report");
  const observed_causal = verifyFabricCausalRun(rawCausal, { ...fabricScope, semanticModelId, dataAgentId });
  const fabric_causal_matches = fabricCausalMatches({ ...fabric, observed_causal });
  requireCheck(fabric_causal_matches, "G6 Fabric causal evidence must match the signed live causal count");
  return { subject_matches, artifact_matches, fresh, horizondb_source_matches: true, load_source_matches: true, load_evaluations_match,
    fabric_scan_matches, fabric_cohorts_match, fabric_causal_matches, ...Object.fromEntries(requiredReports.map((name) => [name, true])) };
}

function verifyReports(payload, signature, policy, context) {
  const key = trustKey(policy);
  const signature_valid = signature.length === 64 && verify(null, payload, key, signature);
  requireCheck(signature_valid, "G6 evidence signature was not verified by the trusted key");
  const evidence = parseJson(payload, "G6 evidence");
  requireCheck(Buffer.from(JSON.stringify(evidence)).equals(payload),
    "G6 evidence must use compact JSON without duplicate keys or trailing bytes");
  requireCheck(exactKeys(evidence, ["schema_version", "purpose", ...observationKeys]) &&
    evidence.schema_version === schemaVersion && evidence.purpose === purpose, "G6 evidence has the wrong schema version or purpose");
  return { ...verifyObservations(evidence, policy, context), signature_valid };
}

export function verifyG6Evidence(payload, signature, policy, { proofPassed, now = Date.now(), ...context }) {
  const checks = { ...verifyReports(payload, signature, policy, { ...context, now }), proof_passed: proofPassed };
  requireCheck(evidenceAdmitted(checks),
    "G6 requires the full Lean proof and implementation gate on the candidate");
  return checks;
}

function digestFile(path, maximum, label) {
  const hash = createHash("sha256");
  readRegular(path, maximum, label, (bytes) => hash.update(bytes));
  return hash.digest("hex");
}

function sha256(bytes) {
  return createHash("sha256").update(bytes).digest("hex");
}

function git(args) {
  const result = spawnSync("git", args, { cwd: root, encoding: "utf8" });
  requireCheck(result.status === 0, "Cannot inspect the G6 candidate checkout");
  return result.stdout.trim();
}

function cleanCheckout() {
  return git(["status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"]) === "" &&
    !git(["ls-files", "-v"]).split("\n").some((entry) => /^[Sa-z] /.test(entry));
}

function readContext(policyPath, artifactPath) {
  const commit = git(["rev-parse", "--verify", "HEAD"]);
  requireCheck(cleanCheckout(), "G6 requires a clean candidate checkout without hidden tracked changes");
  const policyRelative = relative(realpathSync(root), realpathSync(policyPath));
  requireCheck(policyRelative.startsWith("../") || isAbsolute(policyRelative),
    "G6 trust policy must be provisioned outside the candidate checkout");
  const policy = parseJson(readBounded(policyPath, 16_384, "G6 trust policy"), "G6 trust policy");
  const readArtifactDigest = () => digestFile(artifactPath, maxG6ArtifactBytes, "G6 release artifact");
  return { policy, commit, readArtifactDigest };
}

function sourceReaders(sourcesDir) {
  let horizonDbSource, loadSource, loadEvaluations, fabricScan, fabricCohorts, fabricCausal;
  const readHorizonDbSource = () => horizonDbSource ??= readBounded(join(sourcesDir, "horizondb.evidence"),
    maxHorizonDbSourceBytes, "G6 horizondb raw evidence");
  const readLoadSource = () => loadSource ??= readBounded(join(sourcesDir, "load.evidence"), maxLoadSourceBytes, "G6 load raw evidence");
  const readLoadEvaluations = () => loadEvaluations ??= {
    actors: readBounded(join(sourcesDir, "load.actors.csv"), maxActorFixtureBytes, "G6 load evaluation actors raw evidence"),
    before: readBounded(join(sourcesDir, "load.before.json"), maxEvaluationObservationBytes, "G6 load evaluation before raw evidence"),
    after: readBounded(join(sourcesDir, "load.after.json"), maxEvaluationObservationBytes, "G6 load evaluation after raw evidence"),
  };
  const readFabricScan = () => fabricScan ??= {
    inventory: readBounded(join(sourcesDir, "fabric.inventory.json"), maxOneLakeScanBytes, "G6 Fabric inventory raw evidence"),
    scan: readBounded(join(sourcesDir, "fabric.scan.json"), maxOneLakeScanBytes, "G6 Fabric scan raw evidence"),
  };
  const readFabricCohorts = () => fabricCohorts ??= readBounded(join(sourcesDir, "fabric.cohorts.json"),
    maxFabricCohortRunBytes, "G6 Fabric cohorts raw evidence");
  const readFabricCausal = () => fabricCausal ??= readBounded(join(sourcesDir, "fabric.causal.json"),
    maxFabricCausalRunBytes, "G6 Fabric causal raw evidence");
  const digests = new Map();
  const sourceDigests = (name) => {
    if (!digests.has(name)) {
      digests.set(name, digestFile(join(sourcesDir, `${name}.evidence`), 1024 ** 3, `G6 ${name} raw evidence`));
    }
    return digests.get(name);
  };
  return { readHorizonDbSource, readLoadSource, readLoadEvaluations, readFabricScan, readFabricCohorts, readFabricCausal, sourceDigests };
}

export function prepareG6SigningPayload(observationsPath, policyPath, sourcesDir, artifactPath) {
  const { policy, ...context } = readContext(policyPath, artifactPath);
  const sources = sourceReaders(sourcesDir);
  trustKey(policy);
  const input = readBounded(observationsPath, maxG6ReportBytes, "G6 observations");
  const bytes = input.at(-1) === 0x0a ? input.subarray(0, -1) : input;
  const observations = parseJson(bytes, "G6 observations");
  requireCheck(Buffer.from(JSON.stringify(observations)).equals(bytes),
    "G6 observations must use compact JSON without duplicate keys (one final LF is allowed)");
  requireCheck(exactKeys(observations, observationKeys) && exactKeys(observations.metrics, requiredReports),
    "G6 observations must specify the measured subject, window, source runs and all six metric sections");
  const metrics = Object.fromEntries(requiredReports.map((name) => {
    const section = observations.metrics[name];
    requireCheck(section && typeof section === "object" && !Array.isArray(section) &&
      !Object.hasOwn(section, "source_sha256"), `G6 observations: ${name} must be an object without a supplied source digest`);
    const source_sha256 = name === "horizondb" ? sha256(sources.readHorizonDbSource()) :
      name === "load" ? sha256(sources.readLoadSource()) : sources.sourceDigests(name);
    if (name === "load") {
      requireCheck(!Object.hasOwn(section, "evaluation_sha256"),
        "G6 observations: load must not supply evaluation_sha256");
      return [name, { ...section, source_sha256, evaluation_sha256: evaluationDigests(sources.readLoadEvaluations()) }];
    }
    if (name === "prerequisites") {
      const { fabric } = section;
      requireCheck(fabric && typeof fabric === "object" && !Array.isArray(fabric) && !Object.hasOwn(fabric, "scan_sha256"),
        "G6 observations: prerequisites.fabric must be an object without supplied scan_sha256");
      requireCheck(!Object.hasOwn(fabric, "cohort_sha256"), "G6 observations: prerequisites.fabric must not supply cohort_sha256");
      requireCheck(!Object.hasOwn(fabric, "causal_sha256"), "G6 observations: prerequisites.fabric must not supply causal_sha256");
      return [name, { ...section, source_sha256, fabric: {
        ...fabric, scan_sha256: fabricScanDigests(sources.readFabricScan()),
        cohort_sha256: sha256(sources.readFabricCohorts()), causal_sha256: sha256(sources.readFabricCausal()),
      } }];
    }
    return [name, { ...section, source_sha256 }];
  }));
  const evidence = { schema_version: schemaVersion, purpose, ...observations, metrics };
  verifyObservations(evidence, policy, { ...context, ...sources, now: Date.now() });
  const payload = Buffer.from(JSON.stringify(evidence));
  requireCheck(payload.length <= maxG6ReportBytes, "G6 prepared report exceeds the verifier size limit");
  requireCheck(cleanCheckout() && git(["rev-parse", "--verify", "HEAD"]) === context.commit,
    "G6 candidate checkout changed during report preparation");
  return payload;
}

function runProof(command, args) {
  const result = spawnSync(command, args, { cwd: root, stdio: "inherit" });
  requireCheck(result.status === 0, "G6 candidate proof and implementation checks did not pass");
}

function main([mode, reportPath, signaturePath, sourcesDir, artifactPath, ...extra]) {
  const policyPath = process.env.STAFFMATCH_G6_TRUST_POLICY;
  requireCheck((mode === "G6" || mode === "G6-evidence") && extra.length === 0,
    "Usage: verify-gate.sh {G6|G6-evidence} REPORT SIGNATURE SOURCES_DIR ARTIFACT_FILE");
  if (!reportPath || !signaturePath || !sourcesDir || !artifactPath || !policyPath) {
    console.error(`[NOT VERIFIED] ${mode} requires separate evidence: supply a signed report, source files, the release artifact and STAFFMATCH_G6_TRUST_POLICY.`);
    process.exitCode = 1;
    return;
  }
  const { policy, ...context } = readContext(policyPath, artifactPath);
  const payload = readBounded(reportPath, maxG6ReportBytes, "G6 report");
  const signature = readBounded(signaturePath, 64, "G6 signature");
  verifyReports(payload, signature, policy, { ...context, ...sourceReaders(sourcesDir), now: Date.now() });
  runProof("bash", ["scripts/gates/verify-gate.sh", "G0-proof-coverage"]);
  runProof(process.execPath, ["scripts/gates/verify-lean-coverage.mjs", "scope", "--require-full"]);
  const hosted = mode === "G6" ? verifyHostedLean(policy.repository, context.commit) : null;
  const checks = verifyG6Evidence(payload, signature, policy, { ...context, ...sourceReaders(sourcesDir), proofPassed: true });
  requireCheck(cleanCheckout() && git(["rev-parse", "--verify", "HEAD"]) === context.commit,
    "G6 candidate checkout changed during verification");
  if (mode === "G6-evidence") {
    console.log(`[PASS] G6-evidence: ${context.commit} passed local Lean and signed evidence checks (artifact sha256:${policy.artifact_sha256}). Hosted enforcement was not checked; this is not release admission.`);
    return;
  }
  requireCheck(releaseAdmitted({ ...checks, hosted_lean_passed: hosted !== null }),
    "G6 requires both signed evidence and hosted Lean enforcement");
  console.log(`[PASS] G6: ${policy.repository} ${context.commit} passed the full Lean gate, signed evidence and hosted enforcement (artifact sha256:${policy.artifact_sha256}; ruleset ${hosted.rulesetId}, workflow run ${hosted.runId}, attempt ${hosted.attempt}).`);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === realpathSync(process.argv[1])) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(`[FAIL] ${error.message}`);
    process.exitCode = 1;
  }
}
