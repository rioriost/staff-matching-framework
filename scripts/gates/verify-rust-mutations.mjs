import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const VERSION = "27.1.0";
const COMMIT = /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/;
const COUNTER = new Map([
  ["CaughtMutant", "caught"],
  ["MissedMutant", "missed"],
  ["Timeout", "timeout"],
  ["Unviable", "unviable"],
]);

function fail(path, reason) {
  throw new Error(`Rust mutation evidence ${path}: ${reason}`);
}

function isRecord(value) {
  return value !== null && typeof value === "object" &&
    [Object.prototype, null].includes(Object.getPrototypeOf(value));
}

function record(value, path, keys, exact = false) {
  if (!isRecord(value)) fail(path, "expected an object");
  for (const key of keys) {
    if (!Object.hasOwn(value, key)) fail(`${path}.${key}`, "required field is missing");
  }
  if (exact && Reflect.ownKeys(value).length !== keys.length) fail(path, "unexpected fields");
  return value;
}

function integer(value, path, min) {
  if (!Number.isSafeInteger(value) || value < min) fail(path, `expected a safe integer of at least ${min}`);
  return value;
}

function timestamp(value, path) {
  const match = typeof value === "string" && /^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d{1,9}))?Z$/.exec(value);
  if (!match) fail(path, "expected a UTC timestamp from a completed report");
  const date = new Date(`${match[1]}Z`);
  if (!Number.isFinite(date.getTime()) || date.toISOString().slice(0, 19) !== match[1]) {
    fail(path, "invalid UTC timestamp");
  }
  return `${match[1]}.${(match[2] ?? "").padEnd(9, "0")}`;
}

function processStatus(value, path, phase) {
  const result = record(value, path, ["phase", "process_status"]);
  if (result.phase !== phase) fail(`${path}.phase`, `expected ${phase}`);
  const status = result.process_status;
  if (status === "Success" || status === "Timeout") return status;
  if (isRecord(status) && Object.hasOwn(status, "Failure") && Reflect.ownKeys(status).length === 1 &&
      Number.isSafeInteger(status.Failure) && status.Failure > 0 && status.Failure <= 2_147_483_647) {
    return "Failure";
  }
  fail(`${path}.process_status`, "expected Success, Timeout, or a nonzero cargo failure exit code");
}

function phaseVerdict(phases, path, passingTestVerdict) {
  if (!Array.isArray(phases) || phases.length < 1 || phases.length > 2) {
    fail(path, "expected Build and, if successful, Test");
  }
  const build = processStatus(phases[0], `${path}[0]`, "Build");
  if (build !== "Success") {
    if (phases.length !== 1) fail(path, "Test cannot follow an unsuccessful Build");
    return build === "Timeout" ? "Timeout" : "Unviable";
  }
  if (phases.length !== 2) fail(path, "successful Build must be followed by Test");
  const test = processStatus(phases[1], `${path}[1]`, "Test");
  if (test === "Success") return passingTestVerdict;
  return test === "Timeout" ? "Timeout" : "CaughtMutant";
}

function mutationIdentity(mutant, path, packageName) {
  const { package: observedPackage, name, file, span, replacement } =
    record(mutant, path, ["package", "name", "file", "span", "replacement"]);
  if (observedPackage !== packageName) fail(`${path}.package`, `expected ${packageName}`);
  if (typeof file !== "string" || /[\\\0]/.test(file) ||
      file.split("/").some((part) => part === "" || part === "." || part === "..")) {
    fail(`${path}.file`, "expected a canonical tree-relative file");
  }
  const location = (point, key) => {
    const pointPath = `${path}.span.${key}`;
    const { line, column } = record(point, pointPath, ["line", "column"]);
    return [integer(line, `${pointPath}.line`, 1), integer(column, `${pointPath}.column`, 1)];
  };
  const { start, end } = record(span, `${path}.span`, ["start", "end"]);
  const [startLine, startColumn] = location(start, "start");
  const [endLine, endColumn] = location(end, "end");
  if (endLine < startLine || (endLine === startLine && endColumn < startColumn)) {
    fail(`${path}.span`, "end must not precede start");
  }
  const prefix = `${file}:${startLine}:${startColumn}: `;
  if (typeof name !== "string" || !name.startsWith(prefix) || !name.slice(prefix.length).trim()) {
    fail(`${path}.name`, "expected a generator name matching the file and start position");
  }
  if (typeof replacement !== "string") fail(`${path}.replacement`, "expected replacement text");
  // Use the applied edit, not just a label or start coordinate: both can hide duplicates.
  return [name, JSON.stringify([observedPackage, file, startLine, startColumn, endLine, endColumn, replacement])];
}

// The caller verifies the wrapper's provenance; this checks its candidate binding and native report.
export function verifyRustMutationEvidence(evidence, packageName, expectedCommit) {
  if (typeof packageName !== "string" || !packageName.trim()) fail("package", "expected a package name");
  if (typeof expectedCommit !== "string" || !COMMIT.test(expectedCommit)) {
    fail("expected commit", "expected a full lowercase Git commit SHA");
  }
  const { commit, outcomes: report } = record(evidence, "wrapper", ["commit", "outcomes"], true);
  if (commit !== expectedCommit) fail("commit", "recorded commit does not match the candidate commit");

  const path = "outcomes";
  record(report, path, [
    "cargo_mutants_version", "start_time", "end_time", "total_mutants", "success", ...COUNTER.values(), "outcomes",
  ]);
  if (report.cargo_mutants_version !== VERSION) fail(`${path}.cargo_mutants_version`, `expected ${VERSION}`);
  if (timestamp(report.end_time, `${path}.end_time`) < timestamp(report.start_time, `${path}.start_time`)) {
    fail(`${path}.end_time`, "must not precede start_time");
  }
  integer(report.total_mutants, `${path}.total_mutants`, 1);
  for (const key of ["success", ...COUNTER.values()]) integer(report[key], `${path}.${key}`, 0);
  if (report.success !== 0) fail(`${path}.success`, "expected no check-only mutant successes");

  const rows = report.outcomes;
  const rowsPath = `${path}.outcomes`;
  if (!Array.isArray(rows) || rows.length - 1 !== report.total_mutants) {
    fail(rowsPath, "expected one baseline and exactly total_mutants mutant outcomes");
  }
  const baseline = record(rows[0], `${rowsPath}[0]`, ["scenario", "summary", "phase_results"]);
  if (baseline.scenario !== "Baseline" || baseline.summary !== "Success" ||
      phaseVerdict(baseline.phase_results, `${rowsPath}[0].phase_results`, "Success") !== "Success") {
    fail(`${rowsPath}[0]`, "expected a successful unmutated baseline first");
  }

  const counts = { caught: 0, missed: 0, timeout: 0, unviable: 0 };
  const names = new Set();
  const edits = new Set();
  for (let index = 1; index < rows.length; index += 1) {
    const rowPath = `${rowsPath}[${index}]`;
    const row = record(rows[index], rowPath, ["scenario", "summary", "phase_results"]);
    if (row.scenario === "Baseline") fail(`${rowPath}.scenario`, "expected exactly one baseline");
    const { Mutant: mutant } = record(row.scenario, `${rowPath}.scenario`, ["Mutant"], true);
    const mutantPath = `${rowPath}.scenario.Mutant`;
    const [name, identity] = mutationIdentity(mutant, mutantPath, packageName);
    if (edits.has(identity) || names.has(name)) fail(mutantPath, "duplicate mutation identity");
    edits.add(identity);
    names.add(name);
    const counter = COUNTER.get(row.summary);
    if (counter === undefined) fail(`${rowPath}.summary`, "unknown mutant verdict");
    if (row.summary !== phaseVerdict(row.phase_results, `${rowPath}.phase_results`, "MissedMutant")) {
      fail(`${rowPath}.summary`, "verdict disagrees with its phase results");
    }
    counts[counter] += 1;
  }
  for (const [key, count] of Object.entries(counts)) {
    if (report[key] !== count) fail(`${path}.${key}`, "reported count disagrees with mutant outcomes");
  }

  const { caught, missed, timeout, unviable } = counts;
  const viable = caught + missed + timeout;
  if (viable === 0) fail(path, "no viable mutations");
  if (100n * BigInt(caught) < 90n * BigInt(viable)) {
    fail(path, `mutation score is below 90% (${caught}/${viable} caught, ${missed} missed, ${timeout} timed out, ${unviable} unviable)`);
  }
  return { total_mutants: rows.length - 1, ...counts, viable };
}

if (import.meta.main ?? (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href)) {
  try {
    const args = process.argv.slice(2);
    if (args.length !== 4) {
      throw new Error("Usage: verify-rust-mutations.mjs OUTCOMES_JSON PACKAGE EXPECTED_SHA RECORDED_SHA");
    }
    const [file, packageName, expectedCommit, commit] = args;
    const outcomes = JSON.parse(readFileSync(file, "utf8"));
    const { caught, viable, missed, timeout, unviable } =
      verifyRustMutationEvidence({ commit, outcomes }, packageName, expectedCommit);
    console.log(`${packageName}: ${caught}/${viable} caught, ${missed} missed, ${timeout} timed out, ${unviable} unviable`);
    console.log("[PASS] Rust mutation score is at least 90%");
  } catch (error) {
    console.error(`[FAIL] ${error.message}`);
    process.exitCode = 1;
  }
}
