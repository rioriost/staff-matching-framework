import { spawnSync } from "node:child_process";
import { closeSync, existsSync, mkdirSync, mkdtempSync, openSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../../", import.meta.url));
const formal = join(root, "formal");
const read = (file) => readFileSync(join(root, file), "utf8");
const contract = "contracts/invariants.json";
const scopeFile = "contracts/lean-coverage-scope.json";
const sourceChecks = new Map([
  ["governance-tags", {
    args: ["scripts/gates/verify-governance-tags.mjs", "--self-test"],
    evidence: /^\[PASS\] Governance tag and metadata policy: [1-9]\d* Lean certificates across 3 compiled ARM roots$/m,
  }],
  ["analytics-cohort", {
    args: ["fabric/verify-fabric-governance.mjs", "--cohort-oracle"],
    selfTests: ["--test", "fabric/analytics-cohort-policy.test.mjs"],
    usesOracle: true,
    evidence: /^\[OK\] Analytics cohort source conformance: [1-9]\d* Lean oracle cases against model\.bim\.$/m,
  }],
  ["onelake-scan-evidence", {
    args: ["fabric/verify-onelake-scan.test.mjs", "--lean-oracle"],
    selfTests: ["--test", "fabric/verify-onelake-scan.test.mjs"],
    usesOracle: true,
    evidence: /^\[OK\] OneLake scan evidence completeness: [1-9]\d* Lean oracle cases\.$/m,
  }],
  ["fabric-cohort-evidence", {
    args: ["fabric/verify-cohort-run.test.mjs", "--lean-oracle"],
    selfTests: ["--test", "fabric/verify-cohort-run.test.mjs"],
    usesOracle: true,
    evidence: /^\[OK\] Fabric cohort-run evidence: [1-9]\d* Lean suite cases and [1-9]\d* required controls\.$/m,
  }],
  ["fabric-causal-evidence", {
    args: ["fabric/verify-causal-run.test.mjs", "--lean-oracle"],
    selfTests: ["--test", "fabric/verify-causal-run.test.mjs"],
    usesOracle: true,
    evidence: /^\[OK\] Fabric causal-run evidence: [1-9]\d* Lean oracle cases\.$/m,
  }],
  ["recovery-inventory", {
    args: ["scripts/gates/collect-recovery-inventory.test.mjs", "--lean-oracle"],
    usesOracle: true,
    evidence: /^\[OK\] Recovery inventory: [1-9]\d* Lean collection cases\.$/m,
  }],
  ["release-admission", {
    args: ["scripts/gates/verify-g6-oracle.mjs"],
    selfTests: ["--test", "scripts/gates/verify-g6-evidence.test.mjs", "scripts/gates/g6-evidence-metrics.test.mjs",
      "scripts/gates/verify-horizondb-source.test.mjs", "scripts/gates/collect-horizondb-runtime.test.mjs",
      "scripts/gates/verify-load-source.test.mjs", "scripts/gates/collect-g6-evaluations.test.mjs",
      "scripts/gates/verify-hosted-lean.test.mjs",
      "scripts/gates/verify-rust-mutations.test.mjs", "scripts/gates/collect-wasm-boundary.test.mjs", "scripts/gates/verify-wasm-fuzz.test.mjs",
      "scripts/gates/verify-wasm-timing.test.mjs"],
    usesOracle: true,
    evidence: /^\[OK\] G6 evidence conformance: [1-9]\d* Lean oracle cases against the release verifier\.$/m,
  }],
]);
const databaseFixtures = new Map([
  ["audit-cutover", /^\[PASS\] 027\/029 preserve hidden FORCE RLS archives, backfill linked digests, and preserve the reveal boundary\.$/m],
  ["stamp-cutover", /^\[PASS\] Cross-database Stamp cutover drains readers and writers, checks the staged tenant snapshot at activation, and fails closed on handoff rollback\.$/m],
  ["stamp-replication", /^\[PASS\] PG17 logical Stamp replication and audit sequence continuation match the Lean oracle\.$/m],
]);
const oracleDatabaseFixtures = new Set(["stamp-cutover", "stamp-replication"]);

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
  const registeredTheorems = new Map();
  const registeredDefinitions = new Map();
  const usedSuites = new Set();
  const ids = new Set();

  for (const invariant of invariants) {
    const { id, lean_module: module, lean_theorem: primary, sub_theorems: secondary,
      lean_definitions: definitions, proof_suites: bindings } = invariant;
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
    requireCheck(invariant.requires_source_check === undefined ||
      bindings.some((name) => suites[name].source_check === invariant.requires_source_check),
    `${id}: missing ${invariant.requires_source_check} source implementation check`);
    requireCheck(invariant.requires_database_fixture === undefined ||
      bindings.some((name) => suites[name].database_fixture === invariant.requires_database_fixture),
    `${id}: missing ${invariant.requires_database_fixture} database fixture`);
    requireCheck(!invariant.requires_cutover_tls || bindings.some((name) => suites[name].cutover_tls),
      `${id}: missing production TLS cutover evidence`);
    const theorems = new Set([primary, ...secondary]);
    for (const theorem of theorems) {
      requireCheck(/^(?:[A-Za-z][A-Za-z0-9_]*\.)*[a-z][a-z0-9_]*$/.test(theorem), `${id}: invalid theorem name ${theorem}`);
      requireCheck(!registeredTheorems.has(theorem), `${theorem} is mapped more than once`);
      registeredTheorems.set(theorem, module);
    }
    requireCheck(Array.isArray(definitions) && definitions.length > 0, `${id}: no Lean policy definitions`);
    for (const definition of definitions) {
      requireCheck(/^(?:[A-Za-z][A-Za-z0-9_]*\.)*[A-Za-z][A-Za-z0-9_]*$/.test(definition),
        `${id}: invalid policy definition ${definition}`);
      requireCheck(!registeredDefinitions.has(definition), `${definition} is mapped more than once`);
      registeredDefinitions.set(definition, module);
      if (audited) {
        requireCheck([...theorems].some((name) => audited.theorems.get(name)?.uses.has(definition)),
          `${id}: no registered theorem states a property of ${definition}`);
      }
    }
  }
  for (const [name, suite] of Object.entries(suites)) {
    requireCheck(usedSuites.has(name), `${name}: implementation suite has no theorem mapping`);
    requireCheck(/^[a-z][a-z0-9-]*$/.test(name), `Invalid suite name ${name}`);
    const rust = Object.entries(suite.rust ?? {});
    requireCheck(rust.length > 0 || suite.postgres || suite.database_fixture || suite.source_check,
      `${name}: no Rust, PostgreSQL, or source implementation check`);
    requireCheck(suite.database_fixture === undefined ||
      (databaseFixtures.has(suite.database_fixture) && !suite.tls &&
        (!oracleDatabaseFixtures.has(suite.database_fixture) || suite.oracle?.length > 0)),
    `${name}: invalid database fixture or missing generated oracle`);
    requireCheck(suite.source_check === undefined || (sourceChecks.has(suite.source_check) && !suite.tls),
      `${name}: invalid source implementation check`);
    requireCheck(!sourceChecks.get(suite.source_check)?.usesOracle || suite.oracle,
      `${name}: source implementation check requires a generated oracle`);
    requireCheck((suite.rust === undefined || rust.length > 0) && rust.every(([crate, tests]) =>
      /^[a-z][a-z0-9-]*$/.test(crate) && Array.isArray(tests) && tests.length > 0 && new Set(tests).size === tests.length &&
      tests.every((test) => /^[a-z0-9_]+(?:::[a-z0-9_]+)+$/.test(test))),
    `${name}: expected exact, nonempty Rust test selectors`);
    requireCheck(suite.tls === undefined || (suite.tls === true && !suite.postgres),
      `${name}: TLS suites use the provisioned TLS fixture, not the differential SQL fixture`);
    requireCheck(suite.cutover_tls === undefined || (suite.cutover_tls === true && suite.tls && suite.oracle &&
      rust.length > 0 && suites["stamp-cutover"]?.database_fixture === "stamp-cutover"),
    `${name}: cutover TLS requires the generated SQL trace and production Rust cases`);
    if (suite.oracle) {
      requireCheck(Array.isArray(suite.oracle) && suite.oracle.length > 0 &&
        (rust.length > 0 ? /^STAFFMATCH_[A-Z0-9_]+_ORACLE_PATH$/.test(suite.oracle_env) : suite.oracle_env === undefined),
      `${name}: oracle has an invalid input binding`);
    } else {
      requireCheck(suite.oracle_env === undefined, `${name}: oracle input has no generator`);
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
    for (const [theorem, { module }] of audited.theorems) {
      requireCheck(registeredTheorems.get(theorem) === module, `Unmapped Lean theorem or wrong module: ${module} ${theorem}`);
    }
    for (const theorem of registeredTheorems.keys()) {
      requireCheck(audited.theorems.has(theorem), `Registered theorem not found in Lean: ${theorem}`);
    }
    for (const [definition, module] of audited.definitions) {
      requireCheck(registeredDefinitions.get(definition) === module,
        `Unmapped Lean policy definition or wrong module: ${module} ${definition}`);
    }
    for (const definition of registeredDefinitions.keys()) {
      requireCheck(audited.definitions.has(definition), `Registered policy definition not found in Lean: ${definition}`);
    }
  }
  requireCheck(count === registeredTheorems.size && count > 0, "Incorrect theorem count in the invariant registry");
}

export function requireRustPasses(output, tests) {
  for (const test of tests) {
    requireCheck(output.split(/\r?\n/).includes(`test ${test} ... ok`),
      `Required Rust test did not execute successfully: ${test}`);
  }
}

export function measureScope(registry, scope, sourceExists) {
  const { policies, outside_lean_scope: excluded } = scope;
  requireCheck(Array.isArray(policies) && policies.length > 0, "Lean-eligible policy scope is empty");
  requireCheck(Array.isArray(excluded) && excluded.length > 0 &&
    excluded.every(({ area, reason }) => area?.trim() && reason?.trim()), "Missing rationale for Lean scope exclusions");
  const remaining = new Set(registry.invariants.map(({ id }) => id));
  const seen = new Set();
  const uncovered = [];
  const partial = [];
  for (const { id, behavior, sources, invariant, partial_invariant: partialInvariant } of policies) {
    requireCheck(/^[a-z][a-z0-9-]*$/.test(id) && !seen.has(id), `Invalid or duplicate scoped policy: ${id}`);
    seen.add(id);
    requireCheck(behavior?.trim() && Array.isArray(sources) && sources.length > 0 &&
      sources.every((file) => /^[a-zA-Z0-9_./-]+$/.test(file) && !file.startsWith("/") &&
        !file.split("/").includes("..") && sourceExists(file)), `${id}: expected traceable policy sources`);
    if (partialInvariant !== undefined) {
      requireCheck(invariant === null && remaining.delete(partialInvariant),
        `${id}: invalid or already counted partial invariant ${partialInvariant}`);
      partial.push(id);
    }
    if (invariant === null) uncovered.push(id);
    else requireCheck(remaining.delete(invariant), `${id}: unknown or already counted invariant ${invariant}`);
  }
  requireCheck(remaining.size === 0, `Proof bindings missing from the scope inventory: ${[...remaining].join(", ")}`);
  return { covered: policies.length - uncovered.length, total: policies.length, uncovered, partial };
}

export function requireFullScope({ uncovered }) {
  requireCheck(uncovered.length === 0, `Lean release policy coverage is incomplete: ${uncovered.join(", ")}`);
}

export function requirePostgresPlan(tap, file, assertions) {
  const plans = [...tap.matchAll(/^1\.\.([0-9]+)(?:[ \t].*)?$/gm)];
  requireCheck(plans.length === 1 && Number(plans[0][1]) === assertions &&
    !/^(?:not )?ok\b.*#\s*(?:skip|todo)\b/im.test(tap),
  `${file}: required pgTAP plan of ${assertions} assertions is missing, reduced or skipped`);
}

export function readAudit(output, expectedModules) {
  const modules = new Set();
  const theorems = new Map();
  const definitions = new Map();
  for (const line of output.trim().split(/\r?\n/)) {
    const [kind, module, name, ...uses] = line.split(" ");
    if (kind === "MODULE" && module && name === undefined && !modules.has(module)) {
      modules.add(module);
    } else if (kind === "THEOREM" && module && name && !theorems.has(name)) {
      theorems.set(name, { module, uses: new Set(uses) });
    } else if (kind === "DEFINITION" && module && name && uses.length === 0 && !definitions.has(name)) {
      definitions.set(name, module);
    } else {
      throw new Error(`Unexpected Lean audit output: ${line}`);
    }
  }
  for (const module of expectedModules) {
    requireCheck(modules.has(module), `Lean specification module is not imported: ${module}`);
  }
  for (const module of modules) {
    requireCheck(expectedModules.has(module), `Imported Lean specification has no source: ${module}`);
  }
  return { theorems, definitions };
}

function audit(registry) {
  process.stdout.write(run("lake", ["build"], { cwd: formal }));
  const output = run("lake", ["env", "lean", "-DwarningAsError=true", "AxiomCheck.lean"], { cwd: formal });
  const rootModule = "StaffMatchingSpec";
  const specPath = join(formal, rootModule);
  const expectedModules = new Set([rootModule,
    ...readdirSync(specPath, { recursive: true })
      .filter((file) => file.endsWith(".lean"))
      .map((file) => `${rootModule}.${file.slice(0, -5).replaceAll(sep, ".")}`),
  ]);
  const audited = readAudit(output, expectedModules);
  validateCoverage(registry, audited);
  for (const [flag, file] of [
    ["--stdout", "contracts/lean-oracle-vectors.json"],
    ["--production-policy", "contracts/lean-production-policy.json"],
  ]) {
    requireCheck(run("lake", ["exe", "oracle-gen", flag], { cwd: formal }) === read(file),
      `Lean oracle drift: regenerate ${file} with lake exe oracle-gen ${flag}`);
  }
  for (const theorem of JSON.parse(read("contracts/lean-oracle-vectors.json")).theorems_verified) {
    requireCheck(audited.theorems.has(theorem), `Legacy oracle references an unknown theorem: ${theorem}`);
  }
  console.log(`[PASS] Lean model policy coverage: ${audited.definitions.size}/${audited.definitions.size} (100%); ` +
    `${audited.theorems.size} axiom-audited theorems mapped to required implementation suites.`);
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
  console.log(`[CHECK] PostgreSQL: ${file} (${assertions} assertions)`);
  const tap = run("psql", [...args, "-f", file], { stdio: ["ignore", "pipe", "inherit"] });
  requirePostgresPlan(tap, file, assertions);
  writeFileSync(tapFile, tap);
  process.stdout.write(run("prove", ["--exec", "cat", tapFile]));
}

function verifyDatabaseFixture(fixture, args) {
  console.log(`[CHECK] PostgreSQL fixture: ${fixture}`);
  const output = run("bash", ["scripts/gates/verify-database-fixture.sh", fixture, ...args]);
  process.stdout.write(output);
  requireCheck(databaseFixtures.get(fixture).test(output), `${fixture}: missing successful implementation evidence`);
}

function stampRuntimeEndpoints() {
  const base = process.env.STAFFMATCH_TEST_STAMP_RUNTIME_URL;
  requireCheck(base, "STAFFMATCH_TEST_STAMP_RUNTIME_URL must name the restricted disposable TLS fixture URI");
  const url = new URL(base);
  requireCheck(/^postgres(?:ql)?:$/.test(url.protocol) && url.username === "staffmatch_runtime" &&
    !url.searchParams.has("dbname") && !url.searchParams.has("user"), "Expected the restricted Stamp fixture URI");
  url.pathname = "/staffmatch_ci_stamp_source";
  const source = url.href;
  url.pathname = "/staffmatch_ci_stamp_target";
  return { STAFFMATCH_TEST_STAMP_SOURCE_URL: source, STAFFMATCH_TEST_STAMP_TARGET_URL: url.href };
}

function verifyImplementation(suites, dir, tls) {
  const dsn = process.env.TEST_DATABASE_URL;
  requireCheck(tls || dsn, "TEST_DATABASE_URL must point to a disposable migrated, seeded PostgreSQL fixture with pgTAP");
  const temp = mkdtempSync(join(tmpdir(), "staffmatch-proof-"));
  try {
    for (const [name, suite] of Object.entries(suites)) {
      if (Boolean(suite.tls) !== tls || (!suite.rust && !suite.postgres && !suite.database_fixture)) continue;
      console.log(`[CHECK] ${name}`);
      const env = { ...process.env, STAFFMATCH_REQUIRE_LEAN_ORACLES: "1" };
      let oracle;
      if (suite.oracle) {
        oracle = join(dir, `${name}.json`);
        JSON.parse(readFileSync(oracle, "utf8"));
        if (suite.oracle_env) env[suite.oracle_env] = oracle;
      }
      if (suite.cutover_tls) {
        Object.assign(env, stampRuntimeEndpoints());
        verifyDatabaseFixture("stamp-cutover", [join(dir, "stamp-cutover.json"), "--with-tls"]);
      }
      try {
        for (const [crate, tests] of Object.entries(suite.rust ?? {})) {
          console.log(`[CHECK] Rust: ${crate} (${tests.length} exact tests)`);
          const output = run("cargo", ["test", "--color", "never", "--locked", "-p", crate,
            "--lib", "--", "--exact", "--include-ignored", "--test-threads=1", ...tests],
          { env, stdio: ["ignore", "pipe", "inherit"] });
          process.stdout.write(output);
          requireRustPasses(output, tests);
        }
      } finally {
        if (suite.cutover_tls) run("bash", ["scripts/gates/verify-database-fixture.sh", "stamp-cleanup"]);
      }
      if (suite.postgres) verifyPostgres(suite, oracle, dsn, join(temp, `${name}.tap`));
      if (suite.database_fixture) verifyDatabaseFixture(suite.database_fixture, oracle ? [oracle] : []);
    }
  } finally {
    rmSync(temp, { recursive: true });
  }
}

function verifySource(suites, dir) {
  for (const [suite, { source_check: name }] of Object.entries(suites)) {
    if (!name) continue;
    const { args, evidence, selfTests, usesOracle } = sourceChecks.get(name);
    console.log(`[CHECK] Implementation source: ${name}`);
    const input = usesOracle ? openSync(join(dir, `${suite}.json`), "r") : "ignore";
    let output;
    try {
      output = run(process.execPath, args, { stdio: [input, "pipe", "pipe"] });
    } finally {
      if (typeof input === "number") closeSync(input);
    }
    process.stdout.write(output);
    requireCheck(evidence.test(output), `${name}: missing successful implementation evidence`);
    if (selfTests) process.stdout.write(run(process.execPath, selfTests));
  }
}

function main([mode, dir]) {
  const registry = JSON.parse(read(contract));
  validateCoverage(registry);
  const scope = measureScope(registry, JSON.parse(read(scopeFile)), (file) => existsSync(join(root, file)));
  const suites = registry.proof_suites;
  if (mode === "audit") audit(registry);
  else if (mode === "generate" && dir) generate(suites, resolve(dir));
  else if (mode === "implementation" && dir) verifyImplementation(suites, resolve(dir), false);
  else if (mode === "tls" && dir) verifyImplementation(suites, resolve(dir), true);
  else if (mode === "source" && dir) verifySource(suites, resolve(dir));
  else if (mode === "scope" && (dir === undefined || dir === "--require-full")) {
    const { covered, total, uncovered, partial } = scope;
    console.log(`Lean-eligible policies with proof and test bindings: ${covered}/${total} (${(100 * covered / total).toFixed(1)}%)`);
    if (uncovered.length) console.log(`Not covered: ${uncovered.join(", ")}`);
    if (partial.length) console.log(`Partial evidence (not counted): ${partial.join(", ")}`);
    if (dir === "--require-full") requireFullScope(scope);
  } else throw new Error("Usage: verify-lean-coverage.mjs {audit|generate DIR|implementation DIR|tls DIR|source DIR|scope [--require-full]}");
}

if (process.argv[1] && fileURLToPath(import.meta.url) === realpathSync(process.argv[1])) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(`[FAIL] Lean implementation coverage: ${error.message}`);
    process.exitCode = 1;
  }
}
