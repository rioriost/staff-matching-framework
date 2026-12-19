import { spawnSync } from "node:child_process";
import { createHash, createPublicKey, verify } from "node:crypto";
import { closeSync, constants, fstatSync, openSync, readSync, realpathSync } from "node:fs";
import { isAbsolute, join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import { verifyG6Metrics } from "./g6-evidence-metrics.mjs";

const root = fileURLToPath(new URL("../../", import.meta.url));
const purpose = "staffmatch-g6-ga-release";
const maxAgeMs = 7 * 24 * 60 * 60 * 1000;
const requiredReports = ["coverage", "load", "stamp", "pitr", "horizondb", "prerequisites"];
const admissionChecks = ["signature_valid", "subject_matches", "fresh", "proof_passed", ...requiredReports];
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

export function releaseAdmitted(checks) {
  return admissionChecks.every((name) => Object.hasOwn(checks, name) && checks[name] === true);
}

export function windowAllowed({ start_ms, end_ms, now_ms }) {
  return [start_ms, end_ms, now_ms].every((value) => Number.isSafeInteger(value) && value >= 0) &&
    start_ms <= end_ms && end_ms <= now_ms && now_ms - start_ms <= maxAgeMs;
}

export function drillInWindow({ start_ms, incident_ms, resumed_ms, end_ms }) {
  return start_ms <= incident_ms && incident_ms <= resumed_ms && resumed_ms <= end_ms;
}

function verifyReports(payload, signature, policy, { commit, sourceDigests, now }) {
  requireCheck(typeof commit === "string" && commitPattern.test(commit), "Invalid candidate commit");
  const key = trustKey(policy);
  const signature_valid = signature.length === 64 && verify(null, payload, key, signature);
  requireCheck(signature_valid, "G6 evidence signature was not verified by the trusted key");

  const evidence = parseJson(payload, "G6 evidence");
  requireCheck(Buffer.from(JSON.stringify(evidence)).equals(payload),
    "G6 evidence must use compact JSON without duplicate keys or trailing bytes");
  requireCheck(exactKeys(evidence, [
    "schema_version", "purpose", "repository", "commit", "artifact_sha256", "environment",
    "observed_from", "observed_until", "source_runs", "metrics",
  ]) && evidence.schema_version === 3 && evidence.purpose === purpose,
  "G6 evidence has the wrong schema version or purpose");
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
  for (const name of requiredReports) {
    requireCheck(evidence.metrics[name].source_sha256 === sourceDigests(name),
      `G6 ${name} raw evidence digest does not match the signed report`);
  }
  return { signature_valid, subject_matches, fresh, ...Object.fromEntries(requiredReports.map((name) => [name, true])) };
}

export function verifyG6Evidence(payload, signature, policy, { commit, proofPassed, sourceDigests, now = Date.now() }) {
  const checks = verifyReports(payload, signature, policy, { commit, sourceDigests, now });
  requireCheck(releaseAdmitted({ ...checks, proof_passed: proofPassed }),
    "G6 requires the full Lean proof and implementation gate on the candidate");
}

function readRegular(file, maximum, label, consume) {
  let fd;
  try {
    fd = openSync(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const stat = fstatSync(fd);
    requireCheck(stat.isFile() && stat.size > 0 && stat.size <= maximum, `${label}: expected a bounded regular file`);
    const buffer = Buffer.allocUnsafe(Math.min(stat.size, 64 * 1024));
    let remaining = stat.size;
    while (remaining > 0) {
      const read = readSync(fd, buffer, 0, Math.min(remaining, buffer.length), null);
      requireCheck(read > 0, `${label}: file changed while it was read`);
      consume(buffer.subarray(0, read));
      remaining -= read;
    }
    const settled = fstatSync(fd);
    requireCheck(settled.size === stat.size && settled.mtimeMs === stat.mtimeMs && settled.ctimeMs === stat.ctimeMs,
      `${label}: file changed while it was read`);
  } catch (error) {
    if (error.code) throw new Error(`${label}: ${error.code}`);
    throw error;
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
}

function readBounded(file, maximum, label) {
  const chunks = [];
  readRegular(file, maximum, label, (bytes) => chunks.push(Buffer.from(bytes)));
  return Buffer.concat(chunks);
}

function sourceDigest(dir, name) {
  const hash = createHash("sha256");
  readRegular(join(dir, `${name}.evidence`), 1024 ** 3, `G6 ${name} raw evidence`, (bytes) => hash.update(bytes));
  return hash.digest("hex");
}

function git(args) {
  const result = spawnSync("git", args, { cwd: root, encoding: "utf8" });
  requireCheck(result.status === 0, "Cannot inspect the G6 candidate checkout");
  return result.stdout.trim();
}

function runProof(command, args) {
  const result = spawnSync(command, args, { cwd: root, stdio: "inherit" });
  requireCheck(result.status === 0, "G6 candidate proof and implementation checks did not pass");
}

function main([reportPath, signaturePath, sourcesDir, ...extra]) {
  const policyPath = process.env.STAFFMATCH_G6_TRUST_POLICY;
  requireCheck(extra.length === 0, "Usage: verify-gate.sh G6 [REPORT SIGNATURE SOURCES_DIR]");
  if (!reportPath || !signaturePath || !sourcesDir || !policyPath) {
    console.error("[NOT VERIFIED] G6 requires separate evidence: supply a signed report, source files and STAFFMATCH_G6_TRUST_POLICY.");
    process.exitCode = 1;
    return;
  }
  const commit = git(["rev-parse", "--verify", "HEAD"]);
  const clean = () => git(["status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"]) === "" &&
    !git(["ls-files", "-v"]).split("\n").some((entry) => /^[Sa-z] /.test(entry));
  requireCheck(clean(), "G6 requires a clean candidate checkout without hidden tracked changes");
  const policyRelative = relative(realpathSync(root), realpathSync(policyPath));
  requireCheck(policyRelative.startsWith("../") || isAbsolute(policyRelative),
    "G6 trust policy must be provisioned outside the candidate checkout");
  const policy = parseJson(readBounded(policyPath, 16_384, "G6 trust policy"), "G6 trust policy");
  const payload = readBounded(reportPath, 64 * 1024 ** 2, "G6 report");
  const signature = readBounded(signaturePath, 64, "G6 signature");
  const digests = new Map();
  const sourceDigests = (name) => {
    if (!digests.has(name)) digests.set(name, sourceDigest(sourcesDir, name));
    return digests.get(name);
  };
  verifyReports(payload, signature, policy, { commit, sourceDigests, now: Date.now() });
  runProof("bash", ["scripts/gates/verify-gate.sh", "G0-proof-coverage"]);
  runProof(process.execPath, ["scripts/gates/verify-lean-coverage.mjs", "scope", "--require-full"]);
  requireCheck(clean() && git(["rev-parse", "--verify", "HEAD"]) === commit,
    "G6 candidate checkout changed during proof verification");
  verifyG6Evidence(payload, signature, policy, { commit, proofPassed: true, sourceDigests });
  console.log(`[PASS] G6: qualified candidate ${commit} passed the full Lean gate and signed release evidence checks.`);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === realpathSync(process.argv[1])) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(`[FAIL] ${error.message}`);
    process.exitCode = 1;
  }
}
