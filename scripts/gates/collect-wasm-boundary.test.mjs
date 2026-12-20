import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { copyFileSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { delimiter, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { verifyWasmFuzz } from "./verify-wasm-fuzz.mjs";
import { verifyWasmTiming } from "./verify-wasm-timing.mjs";

const script = "scripts/gates/collect-wasm-boundary.sh";
const output = "target/wasm-boundary-evidence";
const rawFuzz = "INFO: seed corpus is empty\n#1000000\tDONE   cov: 42\nDone 1000000 runs in 6 second(s)\n";
const leak = "==42==ERROR: LeakSanitizer: detected memory leaks\n";
const timingStderr = "hook timing stderr\n";
const stableRustc = "rustc 1.100.1 (stable fixture)";
const nightly = "+nightly-2026-12-19";

const stub = `
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const [command, ...args] = process.argv.slice(2);
const { TEST_OS: os, TEST_MODE: mode } = process.env;
const host = os === "linux" ? "x86_64-unknown-linux-gnu" : "aarch64-apple-darwin";
const event = (name) => fs.appendFileSync("target/calls", name + "\\n");
const fuzzDir = "crates/wasm-plugin-host/fuzz";
const target = "target/wasm-boundary-fuzz";
const nightly = ${JSON.stringify(nightly)};

if (command === "uname") {
  assert.deepEqual(args, ["-srm"]);
  console.log(os === "linux" ? "Linux 6.14 x86_64" : "Darwin 24.6 arm64");
} else if (command === "rustc") {
  if (args[0] === "+1.100.1") {
    assert.deepEqual(args, ["+1.100.1", "--version"]);
    console.log(${JSON.stringify(stableRustc)});
  } else {
    assert.deepEqual(args, [nightly, "-vV"]);
    console.log("rustc 1.103.0-nightly (nightly fixture)\\nhost: " + host);
  }
} else if (command === "cargo" && args[1] === "--version") {
  assert.ok(["+1.100.1", nightly].includes(args[0]));
  console.log(args[0] === nightly ? "cargo 1.103.0-nightly (nightly fixture)" : "cargo 1.100.1 (stable fixture)");
} else if (command === "cargo" && args[2] === "--version") {
  assert.deepEqual(args, [nightly, "fuzz", "--version"]);
  console.log("cargo-fuzz 0.13.2");
} else if (command === "cargo" && args[1] === "metadata") {
  assert.deepEqual(args, [nightly, "metadata", "--locked", "--format-version", "1", "--manifest-path", fuzzDir + "/Cargo.toml"]);
  event("metadata");
  console.error("locked metadata stderr");
  if (mode === "bad-metadata") process.exitCode = 17;
} else if (command === "cargo" && args[1] === "fuzz") {
  assert.deepEqual(args, [nightly, "fuzz", "build", "--fuzz-dir", fuzzDir, "--target", host, "--target-dir", target,
    "--codegen-units", "8", "--sanitizer", "address", "host_boundary"]);
  assert.equal(process.env.RUSTFLAGS, undefined);
  assert.equal(process.env.CARGO_ENCODED_RUSTFLAGS, undefined);
  assert.equal(process.env.CUSTOM_LIBFUZZER_PATH, undefined);
  assert.equal(process.env.CUSTOM_LIBFUZZER_STD_CXX, undefined);
  event("build");
  if (mode === "bad-build") {
    console.error("fuzzer build failed");
    process.exit(18);
  }
  const buildDir = path.join(target, host, "release");
  fs.mkdirSync(buildDir, {recursive: true});
  fs.writeFileSync(path.join(buildDir, "host_boundary"),
    '#!/usr/bin/env bash\\nexec node target/tool.cjs host_boundary "$@"\\n', {mode: 0o700});
} else if (command === "host_boundary") {
  assert.equal(process.env.ASAN_OPTIONS, "detect_leaks=1");
  assert.equal(process.env.LSAN_OPTIONS, "");
  assert.equal(process.env.CARGO_TERM_COLOR, "never");
  assert.deepEqual(args.slice(0, 6), ["-seed=1", "-runs=1000000", "-max_len=512", "-timeout=10", "-detect_leaks=1",
    "-rss_limit_mb=2048"]);
  const corpus = args[7];
  assert.equal(args[6], "-artifact_prefix=" + path.dirname(corpus) + "/.artifacts/");
  assert.match(corpus, /^target\\/wasm-boundary-evidence\\/[^/]+\\/\\.corpus$/);
  assert.deepEqual(fs.readdirSync(corpus), []);
  const lines = ${JSON.stringify(rawFuzz)}.split(/(?<=\\n)/);
  fs.writeSync(1, lines[0]);
  fs.writeSync(2, lines.slice(1).join("").replace("#1000000", mode === "fake-fuzz" ? "#999999" : "#1000000"));
  if (mode === "leak") {
    fs.writeSync(2, ${JSON.stringify(leak)});
    process.exitCode = 77;
  }
  event("fuzz finished");
} else if (command === "cargo" && args[1] === "run") {
  assert.deepEqual(args, ["+1.100.1", "run", "--locked", "--release", "--quiet", "-p", "staff-matching-wasm-plugin-host",
    "--example", "hook_timing", "--", "10000"]);
  assert.equal(fs.readFileSync("target/calls", "utf8").split("\\n").at(-2), mode === "bad-build" ? "build" : "fuzz finished");
  event("timing");
  const workload = { samples_ns: Array(10_000).fill(23), max_ns: 23, over_5ms: 0, deadline_exceeded_including_warmup: 0 };
  const workloads = Object.fromEntries(["score", "compliance", "fuel_trap", "compliance_fuel_trap"].map(
    (name) => [name, {...workload}]));
  if (mode === "fake-timing") workloads.score.max_ns = 22;
  const report = { commit: process.env.BENCHMARK_COMMIT, rustc: process.env.BENCHMARK_RUSTC,
    os, arch: host.split("-")[0], logical_cpus: 8, profile: "release", precompiled_fixture: true,
    warmup_per_workload: 3, limit_ns: 5_000_000, workloads };
  const timing = "  " + JSON.stringify(report) + "\\n";
  fs.writeFileSync("target/original-timing", timing);
  fs.writeSync(1, timing);
  fs.writeSync(2, ${JSON.stringify(timingStderr)});
  if (mode === "timing-exit") process.exitCode = 9;
  if (mode === "dirty-after") fs.writeFileSync("tracked.txt", "modified by timing\\n");
} else {
  throw new Error("unexpected command: " + command + " " + args.join(" "));
}
`;

function fixture(t) {
  const path = join("target", `wasm-collector-test-${randomUUID()}`);
  mkdirSync(path, { recursive: true });
  t.after(() => rmSync(path, { recursive: true, force: true }));
  const cwd = resolve(path);
  const env = { ...process.env };
  for (const key of ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE"]) delete env[key];
  const git = (...args) => {
    const result = spawnSync("git", ["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", ...args],
      { cwd, env, encoding: "utf8", timeout: 10_000 });
    assert.equal(result.status, 0, result.error ?? result.stderr);
    return result.stdout.trim();
  };
  const write = (name, value, options) => writeFileSync(join(path, name), value, options);
  const read = (name) => readFileSync(join(path, name), "utf8");
  mkdirSync(join(path, "scripts/gates"), { recursive: true });
  mkdirSync(join(path, "target/bin"), { recursive: true });
  for (const name of ["collect-wasm-boundary.sh", "verify-wasm-fuzz.mjs", "verify-wasm-timing.mjs"]) {
    copyFileSync(fileURLToPath(new URL(name, import.meta.url)), join(path, "scripts/gates", name));
  }
  write(".gitignore", "/target/\n/crates/wasm-plugin-host/fuzz/corpus/\n");
  write("tracked.txt", "original\n");
  write("target/tool.cjs", stub);
  for (const tool of ["cargo", "rustc", "uname"]) {
    write(`target/bin/${tool}`, `#!/usr/bin/env bash\nexec node target/tool.cjs ${tool} "$@"\n`, { mode: 0o700 });
  }
  mkdirSync(join(path, "crates/wasm-plugin-host/fuzz/corpus/host_boundary"), { recursive: true });
  const oldCorpus = "crates/wasm-plugin-host/fuzz/corpus/host_boundary/local-seed";
  write(oldCorpus, "untouched local corpus\n");
  git("init", "-q");
  git("add", ".");
  git("-c", "user.name=Test", "-c", "user.email=test@example.test", "commit", "-qm", "fixture");
  const sha = git("rev-parse", "HEAD");
  const collect = ({ commit = sha, os = "linux", mode = "pass", customDriver = {} } = {}) => {
    const result = spawnSync("bash", [script, commit], {
      cwd, encoding: "utf8", timeout: 10_000,
      env: { ...env, PATH: join(cwd, "target/bin") + delimiter + env.PATH, TEST_OS: os, TEST_MODE: mode,
        ASAN_OPTIONS: "detect_leaks=0:suppressions=ignored", LSAN_OPTIONS: "suppressions=ignored",
        RUSTFLAGS: "-Zsanitizer=none", CARGO_ENCODED_RUSTFLAGS: "-Zsanitizer=none", ...customDriver },
    });

    assert.ifError(result.error);
    const directory = result.stdout.match(/^Wasm boundary evidence: (.+)$/m)?.[1];
    return { ...result, directory, evidence: (name) => readFileSync(join(directory, name), "utf8") };
  };
  return { cwd, collect, git, oldCorpus, read, sha, write };
}

test("preserves exact, valid G6 inputs on Linux and macOS without overwriting a prior run", (t) => {
  const { cwd, collect, oldCorpus, read, sha } = fixture(t);
  const directories = new Set();
  for (const os of ["linux", "macos", "linux"]) {
    const result = collect({ os });
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.directory.startsWith(join(cwd, output, `${os}-${sha}-`)), true);
    assert.equal(statSync(result.directory).mode & 0o777, 0o700);
    assert.equal(directories.has(result.directory), false);
    directories.add(result.directory);
    const manifest = result.evidence("manifest.txt");
    assert.match(manifest, new RegExp(`^commit=${sha}$`, "m"));
    assert.match(manifest, new RegExp(`^os=${os}$`, "m"));
    assert.match(manifest, /^fuzz_exit_code=0\ntiming_exit_code=0\nverification_exit_code=0\ncheckout=clean$/m);
    assert.equal(result.evidence("fuzz.log"), rawFuzz);
    const fuzz = JSON.parse(result.evidence("fuzz.json"));
    assert.deepEqual(fuzz, { commit: sha, os, exit_code: 0, log: rawFuzz });
    verifyWasmFuzz(fuzz, sha, os, 1_000_000);
    const timing = result.evidence("hook-timing.json");
    assert.equal(timing, read("target/original-timing"));
    assert.equal(result.evidence("hook-timing.stderr.log"), timingStderr);
    verifyWasmTiming(JSON.parse(timing), sha, os);
  }
  assert.equal(readdirSync(join(cwd, output)).length, 3);
  assert.equal(read(oldCorpus), "untouched local corpus\n");
});

test("keeps diagnostic libFuzzer overrides out of native qualification", (t) => {
  const { collect } = fixture(t);
  const result = collect({ os: "macos", customDriver: {
    CUSTOM_LIBFUZZER_PATH: "/not-used/test-libfuzzer.a", CUSTOM_LIBFUZZER_STD_CXX: "",
  } });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stderr, /Ignoring custom libFuzzer linkage/);
  assert.match(result.evidence("manifest.txt"), /^fuzz_driver=Cargo.lock-bundled-libfuzzer\nfuzz_rss_limit_mb=2048$/m);
});

test("records the sanitizer's exact nonzero status and measures timing afterward", (t) => {
  const { collect, read, sha } = fixture(t);
  const result = collect({ mode: "leak" });
  assert.equal(result.status, 1);
  assert.equal(read("target/calls"), "metadata\nbuild\nfuzz finished\ntiming\n");
  assert.match(result.evidence("manifest.txt"), /^fuzz_exit_code=77\ntiming_exit_code=0$/m);
  assert.equal(result.evidence("fuzz.log"), rawFuzz + leak);
  assert.deepEqual(JSON.parse(result.evidence("fuzz.json")),
    { commit: sha, os: "linux", exit_code: 77, log: rawFuzz + leak });
  verifyWasmTiming(JSON.parse(result.evidence("hook-timing.json")), sha, "linux");
});

test("does not start collection with a mismatched, dirty, or hidden-index checkout", (t) => {
  const { collect, cwd, git, write } = fixture(t);
  function reject(options, expected) {
    const result = collect(options);
    assert.equal(result.status, 2);
    assert.match(result.stderr, expected);
    assert.equal(existsSync(join(cwd, output)), false);
  }
  reject({ commit: "0".repeat(40) }, /does not match the requested commit/);
  write("tracked.txt", "dirty\n");
  reject({}, /Checkout is dirty/);
  for (const flag of ["assume-unchanged", "skip-worktree"]) {
    git("update-index", `--${flag}`, "tracked.txt");
    reject({}, /without assume-unchanged or skip-worktree/);
    git("update-index", `--no-${flag}`, "tracked.txt");
  }
  assert.equal(existsSync(join(cwd, "target/calls")), false);
});

test("fails on invalid raw evidence, a nonzero timing command or a changed postflight checkout", (t) => {
  const { collect } = fixture(t);
  for (const [mode, diagnostic] of [
    ["fake-fuzz", /DONE progress count must match iterations/],
    ["fake-timing", /score\.max_ns: must match the maximum/],
  ]) {
    const result = collect({ mode });
    assert.equal(result.status, 1);
    assert.match(result.evidence("manifest.txt"), /^fuzz_exit_code=0\ntiming_exit_code=0\nverification_exit_code=1$/m);
    assert.match(result.evidence("verification.log"), diagnostic);
  }
  const timing = collect({ mode: "timing-exit" });
  assert.equal(timing.status, 1);
  assert.match(timing.evidence("manifest.txt"), /^timing_exit_code=9\nverification_exit_code=0$/m);

  const dirty = collect({ mode: "dirty-after" });
  assert.equal(dirty.status, 1);
  assert.match(dirty.evidence("manifest.txt"), /^checkout=failed\ncheckout_problem=Checkout is dirty/m);
});

test("keeps locked metadata failures without running the fuzzer or timing", (t) => {
  const { collect, read } = fixture(t);
  const result = collect({ mode: "bad-metadata" });
  assert.equal(result.status, 1);
  assert.equal(read("target/calls"), "metadata\n");
  assert.match(result.evidence("manifest.txt"), /^metadata_exit_code=17\nfuzz_build_exit_code=not_run\nfuzz_exit_code=not_run\n/m);
  assert.equal(result.evidence("metadata.stderr.log"), "locked metadata stderr\n");
});

test("keeps separate timing evidence when the fuzzer fails to build", (t) => {
  const { collect, read, sha } = fixture(t);
  const result = collect({ mode: "bad-build" });
  assert.equal(result.status, 1);
  assert.equal(read("target/calls"), "metadata\nbuild\ntiming\n");
  assert.match(result.evidence("manifest.txt"), /^fuzz_build_exit_code=18\nfuzz_exit_code=not_run\ntiming_exit_code=0$/m);
  assert.equal(result.evidence("fuzz-build.log"), "fuzzer build failed\n");
  assert.equal(existsSync(join(result.directory, "fuzz.json")), false);
  verifyWasmTiming(JSON.parse(result.evidence("hook-timing.json")), sha, "linux");
});
