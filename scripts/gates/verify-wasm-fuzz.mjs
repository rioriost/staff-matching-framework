import { Buffer } from "node:buffer";

const COMMIT = /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/;
const MIN_ITERATIONS = 1_000_000;
const MAX_LOG_BYTES = 1024 * 1024;
const FIELDS = ["commit", "os", "exit_code", "log"];

const UNSAFE_TEXT = /[\u0000-\u0008\u000b-\u000c\u000e-\u001f\u007f-\u009f\p{Cf}\p{Cs}\p{Zl}\p{Zp}]|\r(?!\n)/u;
const PROGRESS_START = /^#[ \t]*(?:[^ \t]+[ \t]+)?DONE\b/i;
const PROGRESS = /^#([1-9][0-9]*)\tDONE {3}cov: [0-9]+(?: ft: [0-9]+)?(?: corp: [0-9]+\/[0-9]+[KMGT]?b)?(?: lim: [0-9]+)?(?: exec\/s: [0-9]+ rss: [0-9]+Mb)?$/;
const SUMMARY_START = /^Done\b/i;
const SUMMARY = /^Done ([1-9][0-9]*) runs in (?:0|[1-9][0-9]*) second\(s\)$/;
const FAILURE_DIAGNOSTICS = [
  /^(?:error(?:\[[a-z0-9]+\])?|fatal(?: error)?):/i,
  /^(?:(?:SUMMARY|WARNING):[ \t]*)?(?:(?:HW)?Address|Leak|UndefinedBehavior|Memory|Thread)Sanitizer(?::|[ \t]+(?:CHECK failed|has encountered a fatal error)\b)/i,
  /^(?:SUMMARY:[ \t]*libFuzzer:|libFuzzer:[ \t]*(?:abort(?:ed|ing)?|crash|deadly signal|fatal|fuzz target exited|interrupted|out-of-memory|timeout)\b)/i,
  /^(?:ABORTING|Aborted|Abort trap|Segmentation fault|Bus error|Illegal instruction|terminate called)\b|^libc\+\+abi:[ \t]*terminating\b/i,
  /^(?:panic:|thread\b.*\b(?:panicked at|caused non-unwinding panic|has overflowed its stack)\b)/i,
  /(?:^|:[0-9]+(?::[0-9]+)?:[ \t]*)(?:fatal )?runtime error:/i,
];

function fail(path, message) {
  throw new Error(`${path}: ${message}`);
}

export function verifyWasmFuzz(report, commit, os, iterations) {
  if (typeof commit !== "string" || !COMMIT.test(commit)) {
    fail("commit", "expected a full lowercase Git commit SHA");
  }
  if (os !== "linux" && os !== "macos") fail("os", "requested platform must be linux or macos");
  if (!Number.isSafeInteger(iterations) || iterations < MIN_ITERATIONS) {
    fail("iterations", `expected a safe integer of at least ${MIN_ITERATIONS}`);
  }
  if (report === null || typeof report !== "object" ||
      ![Object.prototype, null].includes(Object.getPrototypeOf(report))) {
    fail("report", "expected an object");
  }
  for (const key of FIELDS) {
    if (!Object.hasOwn(report, key)) fail(key, "required field is missing");
  }
  if (Reflect.ownKeys(report).length !== FIELDS.length) fail("report", "unexpected fields");
  if (report.commit !== commit) fail("commit", "does not match the candidate commit");
  if (report.os !== os) fail("os", `expected ${JSON.stringify(os)}`);
  if (report.exit_code !== 0) fail("exit_code", "expected 0");

  verifyWasmFuzzLog(report.log, iterations);
}

export function verifyWasmFuzzLog(log, iterations) {
  if (typeof log !== "string" || log.length > MAX_LOG_BYTES ||
      Buffer.byteLength(log, "utf8") > MAX_LOG_BYTES || !log.trim()) {
    fail("log", `expected nonempty UTF-8 text of at most ${MAX_LOG_BYTES} bytes`);
  }
  if (UNSAFE_TEXT.test(log)) fail("log", "contains control characters or invalid Unicode");

  const count = String(iterations);
  let progressLine = 0;
  let summaryLine = 0;
  let lastNonemptyLine = 0;
  for (const [index, line] of log.split(/\r?\n/).entries()) {
    const text = line.trimStart();
    if (!text) continue;
    const number = index + 1;
    lastNonemptyLine = number;
    const diagnostic = text.replace(/^==[0-9]+==[ \t]*/, "");
    if (FAILURE_DIAGNOSTICS.some((pattern) => pattern.test(diagnostic))) {
      fail("log", `line ${number}: fuzz failure diagnostic`);
    }
    if (PROGRESS_START.test(text)) {
      if (progressLine) fail("log", `line ${number}: duplicate DONE progress record`);
      const match = PROGRESS.exec(line);
      if (!match) fail("log", `line ${number}: malformed DONE progress record`);
      if (match[1] !== count) fail("log", `line ${number}: DONE progress count must match iterations (${count})`);
      progressLine = number;
    }
    if (SUMMARY_START.test(text)) {
      if (summaryLine) fail("log", `line ${number}: duplicate Done summary`);
      const match = SUMMARY.exec(line);
      if (!match) fail("log", `line ${number}: malformed Done summary`);
      if (match[1] !== count) fail("log", `line ${number}: Done summary count must match iterations (${count})`);
      summaryLine = number;
    }
  }
  if (!progressLine) fail("log", "missing DONE progress record");
  if (!summaryLine) fail("log", "missing Done summary");
  if (summaryLine !== lastNonemptyLine) fail("log", "Done summary must be the last nonempty line");
}
