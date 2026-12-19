const COMMIT = /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/;
const LIMIT_NS = 5_000_000;
const MIN_SAMPLES = 10_000;
const MAX_SAMPLES = 1_000_000;
const MAX_RUSTC_LENGTH = 256;
const WORKLOADS = ["score", "compliance", "fuel_trap", "compliance_fuel_trap"];

function fail(path, message) {
  throw new Error(`${path}: ${message}`);
}

function record(value, path, keys) {
  if (value === null || typeof value !== "object" ||
      ![Object.prototype, null].includes(Object.getPrototypeOf(value))) {
    fail(path || "report", "expected an object");
  }
  const prefix = path ? `${path}.` : "";
  for (const key of keys) {
    if (!Object.hasOwn(value, key)) fail(`${prefix}${key}`, "required field is missing");
  }
  if (Reflect.ownKeys(value).length !== keys.length) fail(path || "report", "unexpected fields");
  return value;
}

function exact(value, path, expected) {
  if (value !== expected) fail(path, `expected ${JSON.stringify(expected)}`);
}

function verifyWorkload(workload, path) {
  const { samples_ns, max_ns, over_5ms, deadline_exceeded_including_warmup } = record(workload, path, [
    "samples_ns", "max_ns", "over_5ms", "deadline_exceeded_including_warmup",
  ]);
  const samplesPath = `${path}.samples_ns`;
  if (!Array.isArray(samples_ns) || samples_ns.length < MIN_SAMPLES || samples_ns.length > MAX_SAMPLES) {
    fail(samplesPath, `expected an array of ${MIN_SAMPLES} to ${MAX_SAMPLES} samples`);
  }
  let max = 0;
  let over = 0;
  let firstOver = -1;
  for (let index = 0; index < samples_ns.length; index += 1) {
    const sample = samples_ns[index];
    if (!Object.hasOwn(samples_ns, index) || !Number.isSafeInteger(sample) || sample < 0) {
      fail(`${samplesPath}[${index}]`, "expected a nonnegative safe integer sample in nanoseconds");
    }
    if (sample > max) max = sample;
    if (sample > LIMIT_NS) {
      over += 1;
      if (firstOver === -1) firstOver = index;
    }
  }
  if (max_ns !== max) fail(`${path}.max_ns`, `must match the maximum of samples_ns (${max})`);
  if (over_5ms !== over) fail(`${path}.over_5ms`, `must match the number of samples above ${LIMIT_NS} ns (${over})`);
  if (firstOver !== -1) {
    fail(`${samplesPath}[${firstOver}]`, `${samples_ns[firstOver]} ns exceeds the ${LIMIT_NS} ns (5 ms) limit`);
  }
  exact(deadline_exceeded_including_warmup, `${path}.deadline_exceeded_including_warmup`, 0);
}

export function verifyWasmTiming(report, commit, os) {
  if (typeof commit !== "string" || !COMMIT.test(commit)) {
    fail("commit", "expected a full lowercase Git commit SHA");
  }
  if (os !== "linux" && os !== "macos") fail("os", "requested platform must be linux or macos");
  record(report, "", [
    "commit", "rustc", "os", "arch", "logical_cpus", "profile", "precompiled_fixture",
    "warmup_per_workload", "limit_ns", "workloads",
  ]);
  if (report.commit !== commit) fail("commit", "does not match the candidate commit");
  exact(report.os, "os", os);
  if (report.arch !== "aarch64" && report.arch !== "x86_64") fail("arch", "expected aarch64 or x86_64");
  if (!Number.isSafeInteger(report.logical_cpus) || report.logical_cpus < 1) {
    fail("logical_cpus", "expected a positive safe integer");
  }
  if (typeof report.rustc !== "string" || report.rustc.length > MAX_RUSTC_LENGTH || !report.rustc.trim()) {
    fail("rustc", `expected a nonempty string of at most ${MAX_RUSTC_LENGTH} characters`);
  }
  exact(report.profile, "profile", "release");
  exact(report.precompiled_fixture, "precompiled_fixture", true);
  exact(report.warmup_per_workload, "warmup_per_workload", 3);
  exact(report.limit_ns, "limit_ns", LIMIT_NS);
  const workloads = record(report.workloads, "workloads", WORKLOADS);
  for (const name of WORKLOADS) verifyWorkload(workloads[name], `workloads.${name}`);
}
