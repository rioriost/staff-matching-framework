import assert from "node:assert/strict";
import { test } from "node:test";
import { verifyWasmTiming } from "./verify-wasm-timing.mjs";

const COMMIT = "1a2b".repeat(10);
const LIMIT_NS = 5_000_000;

function timingReport(os = "linux") {
  function workload(max_ns, count = 10_000) {
    const samples_ns = Array(count).fill(max_ns - 1_000);
    samples_ns[count - 1] = max_ns;
    return { samples_ns, max_ns, over_5ms: 0, deadline_exceeded_including_warmup: 0 };
  }
  return {
    commit: COMMIT,
    rustc: "rustc 1.100.1 (20ddd0171 2026-11-25)",
    os,
    arch: os === "linux" ? "x86_64" : "aarch64",
    logical_cpus: 4,
    profile: "release",
    precompiled_fixture: true,
    warmup_per_workload: 3,
    limit_ns: LIMIT_NS,
    workloads: {
      score: workload(120_000),
      compliance: workload(90_000, 10_001),
      fuel_trap: workload(300_000),
      compliance_fuel_trap: workload(280_000),
    },
  };
}

function rejects(change, diagnostic) {
  const report = timingReport();
  change(report);
  assert.throws(() => verifyWasmTiming(report, COMMIT, "linux"), diagnostic);
}

test("accepts both platforms, unequal sample counts, and the inclusive timing and count limits", () => {
  const linux = timingReport();
  const score = linux.workloads.score;
  score.samples_ns = Array(1_000_000).fill(120_000);
  score.samples_ns[0] = 0;
  score.samples_ns[999_999] = score.max_ns = LIMIT_NS;
  assert.equal(verifyWasmTiming(linux, COMMIT, "linux"), undefined);
  const macos = timingReport("macos");
  macos.commit = "1a2b".repeat(16);
  assert.equal(verifyWasmTiming(macos, macos.commit, "macos"), undefined);
});

test("binds the report to a full lowercase candidate SHA and the requested platform", () => {
  const linux = timingReport();
  assert.throws(() => verifyWasmTiming(linux, "1a2b", "linux"), /commit: expected a full lowercase Git commit SHA/);
  assert.throws(() => verifyWasmTiming(linux, COMMIT.toUpperCase(), "linux"), /commit: expected a full lowercase Git commit SHA/);
  assert.throws(() => verifyWasmTiming(linux, "2".repeat(40), "linux"), /commit: does not match the candidate commit/);
  assert.throws(() => verifyWasmTiming(linux, COMMIT, "macos"), /os: expected "macos"/);
  assert.throws(() => verifyWasmTiming(timingReport("windows"), COMMIT, "windows"), /os: requested platform must be linux or macos/);
});

test("requires canonical release, fixture, and machine metadata", () => {
  for (const [field, value] of [
    ["arch", "arm64"],
    ["logical_cpus", 0],
    ["rustc", " "],
    ["rustc", "x".repeat(257)],
    ["profile", "debug"],
    ["precompiled_fixture", false],
    ["warmup_per_workload", 2],
    ["limit_ns", LIMIT_NS + 1],
  ]) {
    rejects((r) => { r[field] = value; }, new RegExp(`^Error: ${field}:`));
  }
});

test("requires exactly the report, workload, and measurement fields", () => {
  rejects((r) => { delete r.rustc; }, /rustc: required field/);
  rejects((r) => { r.notes = "benchmark run"; }, /report: unexpected fields/);
  rejects((r) => { delete r.workloads.compliance_fuel_trap; }, /workloads\.compliance_fuel_trap: required field/);
  rejects((r) => { r.workloads.other = r.workloads.score; }, /workloads: unexpected fields/);
  rejects((r) => { delete r.workloads.score.max_ns; }, /workloads\.score\.max_ns: required field/);
  rejects((r) => { r.workloads.score.mean_ns = 119_000; }, /workloads\.score: unexpected fields/);
});

test("requires bounded, dense arrays of nonnegative safe integer samples", () => {
  for (const length of [9_999, 1_000_001]) {
    rejects((r) => { r.workloads.score.samples_ns.length = length; },
      /workloads\.score\.samples_ns: expected an array of 10000 to 1000000 samples/);
  }
  rejects((r) => { delete r.workloads.score.samples_ns[10]; }, /workloads\.score\.samples_ns\[10\]: expected a nonnegative safe integer/);
  for (const value of [-1, 100.5, Number.MAX_SAFE_INTEGER + 1]) {
    rejects((r) => { r.workloads.score.samples_ns[10] = value; },
      /workloads\.score\.samples_ns\[10\]: expected a nonnegative safe integer/);
  }
});

test("recomputes both summaries and rejects even a correctly reported single outlier", () => {
  rejects((r) => { r.workloads.fuel_trap.max_ns -= 1; }, /workloads\.fuel_trap\.max_ns: must match the maximum/);
  const report = timingReport();
  const workload = report.workloads.compliance_fuel_trap;
  workload.samples_ns[1147] = workload.max_ns = LIMIT_NS + 1;
  assert.throws(() => verifyWasmTiming(report, COMMIT, "linux"),
    /workloads\.compliance_fuel_trap\.over_5ms: must match the number of samples above 5000000 ns \(1\)/);
  workload.over_5ms = 1;
  assert.throws(() => verifyWasmTiming(report, COMMIT, "linux"),
    /workloads\.compliance_fuel_trap\.samples_ns\[1147\]: 5000001 ns exceeds the 5000000 ns/);
});

test("rejects a deadline interruption even if every retained sample is in budget", () => {
  rejects((r) => { r.workloads.compliance.deadline_exceeded_including_warmup = 1; },
    /workloads\.compliance\.deadline_exceeded_including_warmup: expected 0/);
});
