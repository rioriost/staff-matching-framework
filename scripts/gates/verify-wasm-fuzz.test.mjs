import assert from "node:assert/strict";
import { test } from "node:test";
import { verifyWasmFuzz } from "./verify-wasm-fuzz.mjs";

const COMMIT = "1a2b".repeat(10);
const ITERATIONS = 1_000_000;
const MAX_LOG_BYTES = 1024 * 1024;
const progress = (count = ITERATIONS) =>
  `#${count}\tDONE   cov: 4002 ft: 5843 corp: 168/4275b lim: 512 exec/s: 3610 rss: 548Mb`;
const summary = (count = ITERATIONS) => `Done ${count} runs in 277 second(s)`;

function fuzzReport(log = [progress(), summary(), ""].join("\n")) {
  return { commit: COMMIT, os: "linux", exit_code: 0, log };
}

function verify(report, iterations = ITERATIONS) {
  return verifyWasmFuzz(report, COMMIT, "linux", iterations);
}

test("accepts native completion records, benign compiler and fuzz output, and both platforms", () => {
  const log = [
    "   Compiling libfuzzer-sys v0.4.13",
    "     Running `ASAN_OPTIONS=detect_leaks=1 rustc -Zsanitizer=address`",
    "WARNING: libFuzzer: failed to find function \"__sanitizer_acquire_crash_state\".",
    "#42\tWARN   cov: 17 ft: 21",
    "#103\tNEW    cov: 19 ft: 24 corp: 3/25b",
    "\tNEW_FUNC[1/1]: 0xa1234 in catch_unwind_and_record_trap",
    progress(),
    "###### Recommended dictionary. ######",
    "\"wasmtime.error\" # Uses: 1678",
    "###### End of recommended dictionary. ######",
    summary(),
    "\t",
    "",
  ].join("\n");
  assert.equal(verify(fuzzReport(log)), undefined);

  const sha256 = "1a2b".repeat(16);
  const iterations = Number.MAX_SAFE_INTEGER;
  const macos = {
    ...fuzzReport([progress(iterations), `Done ${iterations} runs in 0 second(s)`].join("\r\n")),
    commit: sha256, os: "macos",
  };
  assert.equal(verifyWasmFuzz(macos, sha256, "macos", iterations), undefined);
});

test("requires the exact inner shape, candidate identity, and numeric zero exit status", () => {
  const report = fuzzReport();
  for (const input of [null, [], Object.create(report)]) {
    assert.throws(() => verify(input), /report: expected an object/);
  }
  for (const key of Object.keys(report)) {
    const missing = { ...report };
    delete missing[key];
    assert.throws(() => verify(missing), { message: `${key}: required field is missing` });
  }
  assert.throws(() => verify({ ...report, iterations: ITERATIONS }), /report: unexpected fields/);
  for (const commit of [COMMIT.slice(0, 7), COMMIT.toUpperCase(), `${COMMIT}\n`, null]) {
    assert.throws(() => verifyWasmFuzz(report, commit, "linux", ITERATIONS), /commit: expected a full lowercase Git commit SHA/);
  }
  assert.throws(() => verify({ ...report, commit: "0".repeat(40) }), /commit: does not match the candidate commit/);
  assert.throws(() => verifyWasmFuzz(report, COMMIT, "macos", ITERATIONS), /os: expected "macos"/);
  assert.throws(() => verifyWasmFuzz(report, COMMIT, "darwin", ITERATIONS), /os: requested platform must be linux or macos/);
  for (const exit_code of [1, -1, "0", false]) {
    assert.throws(() => verify({ ...report, exit_code }), /exit_code: expected 0/);
  }
});

test("requires a safe integer iteration count at or above one million", () => {
  for (const count of [999_999, 1_000_000.5, "1000000", Number.MAX_SAFE_INTEGER + 1, Infinity]) {
    assert.throws(() => verify(fuzzReport(), count), /iterations: expected a safe integer of at least 1000000/);
  }
});

test("bounds the log by UTF-8 bytes and rejects ambiguous line or display controls", () => {
  const { log } = fuzzReport();
  const available = MAX_LOG_BYTES - log.length - 1;
  const filler = "é".repeat(Math.floor(available / 2)) + "x".repeat(available % 2);
  assert.equal(verify(fuzzReport(`${filler}\n${log}`)), undefined);
  for (const invalid of [null, "", " \t\n", `${filler}x\n${log}`]) {
    assert.throws(() => verify(fuzzReport(invalid)), /log: expected nonempty UTF-8 text of at most 1048576 bytes/);
  }
  for (const invalid of ["\0", "\r", "\b", "\v", "\f", "\x1b[31m", "\x7f", "\x85", "\u2028", "\u2029", "\u202e", "\u200b", "\ud800"]) {
    assert.throws(() => verify(fuzzReport(`note${invalid}text\n${log}`)),
      /log: contains control characters or invalid Unicode/, JSON.stringify(invalid));
  }
});

test("requires exactly one canonical DONE progress record matching iterations", () => {
  assert.throws(() => verify(fuzzReport(summary())), /log: missing DONE progress record/);
  for (const line of [
    "#1000000\tDONE",
    "#1000000\tDONE   cov:",
    `${progress()} ft:`,
    progress("01000000"),
    progress("1e6"),
    progress("+1000000"),
    progress().replace("\t", " "),
    ` ${progress()}`,
  ]) {
    assert.throws(() => verify(fuzzReport(`${line}\n${summary()}`)), /log: line 1: malformed DONE progress record/);
  }
  assert.throws(() => verify(fuzzReport(`${progress(1_000_001)}\n${summary()}`)), /DONE progress count must match iterations/);
  for (const line of [progress(), progress(1_000_001), progress("01000000")]) {
    assert.throws(() => verify(fuzzReport(`${progress()}\n${line}\n${summary()}`)), /log: line 2: duplicate DONE progress record/);
  }
});

test("requires exactly one canonical matching summary as the last nonempty line", () => {
  assert.throws(() => verify(fuzzReport(progress())), /log: missing Done summary/);
  for (const line of [
    "Done 1000000 runs in 277 second",
    "Done 1000000 runs in 277",
    "Done 1000000 runs in 0277 second(s)",
    summary("01000000"),
    summary("1000000.0"),
    summary("1,000,000"),
    `${summary()} `,
  ]) {
    assert.throws(() => verify(fuzzReport(`${progress()}\n${line}`)), /log: line 2: malformed Done summary/);
  }
  assert.throws(() => verify(fuzzReport(`${progress()}\n${summary(1_000_001)}`)), /Done summary count must match iterations/);
  assert.throws(() => verify(fuzzReport(`${progress()}\n${summary()}\n${summary()}`)), /log: line 3: duplicate Done summary/);
  assert.throws(() => verify(fuzzReport(`${progress()}\n${summary()}\nINFO: appended text`)), /log: Done summary must be the last nonempty line/);
});

test("rejects crash, panic, and sanitizer diagnostics without trusting a zero exit status", () => {
  const diagnostics = [
    "==37766==ERROR: LeakSanitizer: detected memory leaks",
    "SUMMARY: AddressSanitizer: 1384 byte(s) leaked in 6 allocation(s).",
    "AddressSanitizer:DEADLYSIGNAL",
    "==17==LeakSanitizer has encountered a fatal error.",
    "SUMMARY: UndefinedBehaviorSanitizer: undefined-behavior input.cc:20:4",
    "input.cc:20:4: runtime error: signed integer overflow",
    "==17== ERROR: libFuzzer: deadly signal",
    "libFuzzer: timeout after 10 seconds",
    "   thread '<unnamed>' (20) panicked at crates/example.rs:17:4:",
    "thread caused non-unwinding panic. aborting.",
    "fatal runtime error: stack overflow, aborting",
    "Abort trap: 6",
    "Error: Fuzz target exited with exit status: 1",
  ];
  for (const diagnostic of diagnostics) {
    assert.throws(() => verify(fuzzReport([diagnostic, progress(), summary()].join("\n"))),
      { message: "log: line 1: fuzz failure diagnostic" }, diagnostic);
  }
  const macos = { ...fuzzReport([progress(), "Done 1000000 runs in 539 second(s)", "", diagnostics[0]].join("\n")), os: "macos" };
  assert.throws(() => verifyWasmFuzz(macos, COMMIT, "macos", ITERATIONS),
    { message: "log: line 4: fuzz failure diagnostic" });
});
