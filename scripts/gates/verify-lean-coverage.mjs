import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../../", import.meta.url));
const formal = join(root, "formal");
const read = (file) => readFileSync(join(root, file), "utf8");
const contract = "contracts/invariants.json";

function requireCheck(condition, message) {
  if (!condition) throw new Error(message);
}

function run(command, args, options = {}) {
  const result = spawnSync(command, args, { cwd: root, encoding: "utf8", maxBuffer: 64 * 1024 * 1024, ...options });
  if (result.stderr) process.stderr.write(result.stderr);
  if (result.error || result.status !== 0) {
    if (result.stdout) process.stderr.write(result.stdout);
    throw new Error(`${command}: ${result.error?.message ?? (result.signal || `exit code ${result.status}`)}`);
  }
  return result.stdout;
}

export function validateCoverage(registry, audited) {
  const { invariants, proof_suites: suites, theorems_count: count } = registry;
  const registered = new Map();
  const usedSuites = new Set();
  const ids = new Set();

  for (const invariant of invariants) {
    const { id, lean_module: module, lean_theorem: primary, sub_theorems: secondary, proof_suites: bindings } = invariant;
    requireCheck(!ids.has(id), `Duplicate invariant ${id}`);
    ids.add(id);
    requireCheck(Array.isArray(bindings) && bindings.length > 0, `${id}: no implementation suites`);
    for (const name of bindings) {
      requireCheck(Object.hasOwn(suites, name), `${id}: unknown implementation suite ${name}`);
      usedSuites.add(name);
    }
    requireCheck(!invariant.requires_postgres || bindings.some((name) => suites[name].postgres),
      `${id}: missing PostgreSQL implementation check`);
    requireCheck(!invariant.requires_tls || bindings.some((name) => suites[name].tls === true),
      `${id}: missing TLS implementation check`);
    for (const theorem of new Set([primary, ...secondary])) {
      requireCheck(/^[a-z][a-z0-9_]*$/.test(theorem), `${id}: invalid theorem name ${theorem}`);
      requireCheck(!registered.has(theorem), `${theorem} is mapped more than once`);
      registered.set(theorem, module);
    }
  }
  for (const [name, suite] of Object.entries(suites)) {
    requireCheck(usedSuites.has(name), `${name}: implementation suite has no theorem mapping`);
    requireCheck(/^[a-z][a-z0-9-]*$/.test(name), `Invalid suite name ${name}`);
    const rust = Object.entries(suite.rust ?? {});
    requireCheck(rust.length > 0 && rust.every(([crate, tests]) =>
      /^[a-z][a-z0-9-]*$/.test(crate) && Array.isArray(tests) && tests.length > 0 && new Set(tests).size === tests.length &&
      tests.every((test) => /^[a-z0-9_]+(?:::[a-z0-9_]+)+$/.test(test))),
    `${name}: expected exact, nonempty Rust test selectors`);
    requireCheck(suite.tls === undefined || (suite.tls === true && !suite.oracle && !suite.postgres),
      `${name}: TLS suites use the provisioned TLS fixture, not the differential SQL fixture`);
    if (suite.oracle) {
      requireCheck(Array.isArray(suite.oracle) && suite.oracle.length > 0 && /^STAFFMATCH_[A-Z0-9_]+_ORACLE_PATH$/.test(suite.oracle_env),
        `${name}: oracle has no Rust input binding`);
    }
    if (suite.postgres) {
      const { file, variable, assertions } = suite.postgres;
      requireCheck(/^db\/tests\/pgtap\/(?:joint\/)?[a-z_]+\.sql$/.test(file),
        `${name}: invalid pgTAP suite path`);
      requireCheck(suite.oracle ? /^[a-z_]+$/.test(variable) && typeof variable === "string" : variable === undefined,
        `${name}: pgTAP oracle input does not match its suite`);
      requireCheck(Number.isSafeInteger(assertions) && assertions > 0, `${name}: no required pgTAP assertion count`);
    }
  }
  if (audited) {
    for (const [theorem, module] of audited) {
      requireCheck(registered.get(theorem) === module, `Unmapped Lean theorem or wrong module: ${module} ${theorem}`);
    }
    for (const theorem of registered.keys()) {
      requireCheck(audited.has(theorem), `Registered theorem not found in Lean: ${theorem}`);
    }
  }
  requireCheck(count === registered.size && count > 0, "Incorrect theorem count in the invariant registry");
}

export function requireRustPasses(output, tests) {
  for (const test of tests) {
    requireCheck(output.split(/\r?\n/).includes(`test ${test} ... ok`),
      `Required Rust test did not execute successfully: ${test}`);
  }
}

export function requirePostgresPlan(tap, file, assertions) {
  const plans = [...tap.matchAll(/^1\.\.([0-9]+)(?:[ \t].*)?$/gm)];
  requireCheck(plans.length === 1 && Number(plans[0][1]) === assertions &&
    !/^(?:not )?ok\b.*#\s*(?:skip|todo)\b/im.test(tap),
  `${file}: required pgTAP plan of ${assertions} assertions is missing, reduced or skipped`);
}

function audit(registry) {
  process.stdout.write(run("lake", ["build"], { cwd: formal }));
  const output = run("lake", ["env", "lean", "-DwarningAsError=true", "AxiomCheck.lean"], { cwd: formal });
  const audited = new Map();
  for (const line of output.trim().split(/\r?\n/)) {
    const match = /^THEOREM (\S+) (\S+)$/.exec(line);
    requireCheck(match && !audited.has(match[2]), `Unexpected Lean audit output: ${line}`);
    audited.set(match[2], match[1]);
  }
  validateCoverage(registry, audited);
  for (const [flag, file] of [
    ["--stdout", "contracts/lean-oracle-vectors.json"],
    ["--production-policy", "contracts/lean-production-policy.json"],
  ]) {
    requireCheck(run("lake", ["exe", "oracle-gen", flag], { cwd: formal }) === read(file),
      `Lean oracle drift: regenerate ${file} with lake exe oracle-gen ${flag}`);
  }
  for (const theorem of JSON.parse(read("contracts/lean-oracle-vectors.json")).theorems_verified) {
    requireCheck(audited.has(theorem), `Legacy oracle references an unknown theorem: ${theorem}`);
  }
  console.log(`[PASS] ${audited.size} Lean theorems have valid axioms and registered implementation suites.`);
}

function generate(suites, dir) {
  mkdirSync(dir, { recursive: true });
  for (const [name, suite] of Object.entries(suites)) {
    if (!suite.oracle) continue;
    const output = run("lake", ["exe", "oracle-gen", ...suite.oracle], { cwd: formal });
    JSON.parse(output);
    writeFileSync(join(dir, `${name}.json`), output);
  }
}

function verifyPostgres(suite, oracle, dsn, tapFile) {
  const { file, variable, assertions } = suite.postgres;
  const args = ["-XqAt", "--dbname", dsn, "-v", "ON_ERROR_STOP=1"];
  if (variable) args.push("-v", `${variable}=${oracle}`);
  const tap = run("psql", [...args, "-f", file]);
  requirePostgresPlan(tap, file, assertions);
  writeFileSync(tapFile, tap);
  process.stdout.write(run("prove", ["--exec", "cat", tapFile]));
}

function verifyImplementation(suites, dir, tls) {
  const dsn = process.env.TEST_DATABASE_URL;
  requireCheck(tls || dsn, "TEST_DATABASE_URL must point to a disposable migrated, seeded PostgreSQL fixture with pgTAP");
  const temp = mkdtempSync(join(tmpdir(), "staffmatch-proof-"));
  try {
    for (const [name, suite] of Object.entries(suites)) {
      if (Boolean(suite.tls) !== tls) continue;
      console.log(`[CHECK] ${name}`);
      const env = { ...process.env };
      let oracle;
      if (suite.oracle) {
        oracle = join(dir, `${name}.json`);
        JSON.parse(readFileSync(oracle, "utf8"));
        env.STAFFMATCH_REQUIRE_LEAN_ORACLES = "1";
        env[suite.oracle_env] = oracle;
      }
      for (const [crate, tests] of Object.entries(suite.rust)) {
        const output = run("cargo", ["test", "--color", "never", "--locked", "-p", crate,
          "--lib", "--", "--exact", "--include-ignored", "--test-threads=1", ...tests], { env });
        process.stdout.write(output);
        requireRustPasses(output, tests);
      }
      if (suite.postgres) verifyPostgres(suite, oracle, dsn, join(temp, `${name}.tap`));
    }
  } finally {
    rmSync(temp, { recursive: true });
  }
}

function main([mode, dir]) {
  const registry = JSON.parse(read(contract));
  validateCoverage(registry);
  const suites = registry.proof_suites;
  if (mode === "audit") audit(registry);
  else if (mode === "generate" && dir) generate(suites, resolve(dir));
  else if (mode === "implementation" && dir) verifyImplementation(suites, resolve(dir), false);
  else if (mode === "tls") verifyImplementation(suites, null, true);
  else throw new Error("Usage: verify-lean-coverage.mjs {audit|generate DIR|implementation DIR|tls}");
}

if (process.argv[1] && fileURLToPath(import.meta.url) === resolve(process.argv[1])) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(`[FAIL] Lean implementation coverage: ${error.message}`);
    process.exitCode = 1;
  }
}
