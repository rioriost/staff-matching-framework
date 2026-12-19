import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmdirSync, rmSync, symlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { measureScope, readAudit, requireFullScope, requirePostgresPlan, requireRustPasses, validateCoverage } from "./verify-lean-coverage.mjs";

const loadRegistry = () => JSON.parse(readFileSync(new URL("../../contracts/invariants.json", import.meta.url)));
const loadScope = () => JSON.parse(readFileSync(new URL("../../contracts/lean-coverage-scope.json", import.meta.url)));
const auditFor = (registry) => ({
  theorems: new Map(registry.invariants.flatMap((entry) =>
    [entry.lean_theorem, ...entry.sub_theorems].map((theorem) => [theorem, {
      module: entry.lean_module, uses: new Set(entry.lean_definitions),
    }]))),
  definitions: new Map(registry.invariants.flatMap((entry) =>
    entry.lean_definitions.map((definition) => [definition, entry.lean_module]))),
});

test("a kernel theorem missing from the registry fails coverage", () => {
  const registry = loadRegistry();
  const audited = auditFor(registry);
  validateCoverage(registry, audited);
  audited.theorems.set("unmapped_release_theorem", { module: "StaffMatchingSpec.TenancyAndPii", uses: new Set() });
  assert.throws(() => validateCoverage(registry, audited), /Unmapped Lean theorem/);
});

test("new policies fail unless registered with a proposition about the policy in that invariant", () => {
  const registry = loadRegistry();
  const audited = auditFor(registry);
  const invariant = registry.invariants[0];
  audited.definitions.set("newPolicy", invariant.lean_module);
  assert.throws(() => validateCoverage(registry, audited), /Unmapped Lean policy definition.*newPolicy/);
  invariant.lean_definitions.push("newPolicy");
  audited.theorems.get(registry.invariants[1].lean_theorem).uses.add("newPolicy");
  assert.throws(() => validateCoverage(registry, audited), /no registered theorem states a property of newPolicy/);
  audited.theorems.get(invariant.lean_theorem).uses.add("newPolicy");
  validateCoverage(registry, audited);
});

test("Lean source modules omitted from the imported proof audit fail coverage", () => {
  const modules = new Set(["StaffMatchingSpec", "StaffMatchingSpec.NewPolicy"]);
  const audit = "MODULE StaffMatchingSpec\nDEFINITION StaffMatchingSpec.NewPolicy newPolicy";
  assert.throws(() => readAudit(audit, modules), /specification module is not imported: StaffMatchingSpec.NewPolicy/);
  const audited = readAudit(`${audit}\nMODULE StaffMatchingSpec.NewPolicy`, modules);
  assert.equal(audited.definitions.get("newPolicy"), "StaffMatchingSpec.NewPolicy");
});

test("running the gate from a symlink cannot silently skip validation", () => {
  const temp = mkdtempSync(join(tmpdir(), "staffmatch-proof-test-"));
  const entry = join(temp, "verify.mjs");
  try {
    symlinkSync(fileURLToPath(new URL("./verify-lean-coverage.mjs", import.meta.url)), entry);
    const result = spawnSync(process.execPath, [entry, "invalid-mode"], { encoding: "utf8" });
    assert.equal(result.status, 1);
    assert.match(result.stderr, /Usage: verify-lean-coverage\.mjs/);
  } finally {
    rmSync(entry, { force: true });
    rmdirSync(temp);
  }
});

test("required PostgreSQL and TLS coverage cannot silently disappear", () => {
  const registry = loadRegistry();
  delete registry.proof_suites["legacy-pii"].postgres;
  delete registry.proof_suites["shared-pii"].postgres;
  assert.throws(() => validateCoverage(registry), /missing PostgreSQL implementation check/);
  const withoutTls = loadRegistry();
  delete withoutTls.proof_suites["production-tls"].tls;
  assert.throws(() => validateCoverage(withoutTls), /missing TLS implementation check/);
});

test("Rust suites cannot declare generated inputs without a generator", () => {
  const registry = loadRegistry();
  delete registry.proof_suites["runtime-membership"].oracle;
  assert.throws(() => validateCoverage(registry), /runtime-membership: oracle input has no generator/);
});

test("SQL-only policies need an executable check without a made-up Rust binding", () => {
  const registry = loadRegistry();
  validateCoverage(registry);
  delete registry.invariants.find(({ id }) => id === "INV-AI-09").requires_postgres;
  delete registry.proof_suites["ai-review"].postgres;
  assert.throws(() => validateCoverage(registry), /ai-review: no Rust, PostgreSQL, or source implementation check/);
});

test("Rust tag parity cannot substitute for compiled governance evidence", () => {
  const registry = loadRegistry();
  const suite = registry.proof_suites["governance-tags"];
  delete suite.source_check;
  assert.throws(() => validateCoverage(registry), /missing governance-tags source implementation check/);
  suite.source_check = "arbitrary-command";
  registry.invariants.find(({ id }) => id === "INV-TAGS-19").requires_source_check = "arbitrary-command";
  assert.throws(() => validateCoverage(registry), /invalid source implementation check/);
});

test("analytics source conformance cannot fall back to a static check without an oracle", () => {
  const registry = loadRegistry();
  delete registry.proof_suites["analytics-cohort"].oracle;
  assert.throws(() => validateCoverage(registry), /source implementation check requires a generated oracle/);
});

test("the Stamp cutover fixture and its generated trace cannot be omitted", () => {
  const registry = loadRegistry();
  delete registry.proof_suites["stamp-cutover"].oracle;
  assert.throws(() => validateCoverage(registry), /stamp-cutover: invalid database fixture or missing generated oracle/);

  delete registry.proof_suites["stamp-cutover"].database_fixture;
  assert.throws(() => validateCoverage(registry), /INV-STAMP-24: missing stamp-cutover database fixture/);
});

test("Stamp publication coverage requires a generated oracle and the real replication fixture", () => {
  const registry = loadRegistry();
  delete registry.proof_suites["stamp-replication"].oracle;
  assert.throws(() => validateCoverage(registry), /stamp-replication: invalid database fixture or missing generated oracle/);

  registry.proof_suites["stamp-replication"].database_fixture = "stamp-cutover";
  assert.throws(() => validateCoverage(registry), /INV-STAMP-25: missing stamp-replication database fixture/);
});

test("a single shared TLS fixture cannot substitute for TLS across a cutover", () => {
  const registry = loadRegistry();
  delete registry.proof_suites["stamp-routing"].cutover_tls;
  assert.throws(() => validateCoverage(registry), /INV-STAMP-24: missing production TLS cutover evidence/);
});

test("an eligible but unmodeled behavior stays in the release denominator", () => {
  const registry = loadRegistry();
  const scope = loadScope();
  const before = measureScope(registry, scope, () => true);
  scope.policies.push({
    id: "new-rule", behavior: "New implementation policy", sources: ["src/policy.rs"], invariant: null,
  });
  const after = measureScope(registry, scope, () => true);
  assert.equal(after.total, before.total + 1);
  assert.equal(after.covered, before.covered);
  assert.throws(() => requireFullScope(after), /incomplete:.*new-rule/);
});

test("scope accounting cannot count the same invariant twice or omit a bound policy", () => {
  const registry = loadRegistry();
  const scope = loadScope();
  const bound = scope.policies.find(({ invariant }) => invariant !== null);
  const newPolicy = { ...bound, id: "duplicated-invariant" };
  scope.policies.push(newPolicy);
  assert.throws(() => measureScope(registry, scope, () => true), /already counted invariant/);
  scope.policies.pop();
  scope.policies = scope.policies.filter((policy) => policy !== bound);
  assert.throws(() => measureScope(registry, scope, () => true), /bindings missing from the scope inventory/);
});

test("partially verified policies still block a release", () => {
  const registry = loadRegistry();
  const scope = loadScope();
  const audit = scope.policies.find(({ id }) => id === "audit-chain-structure");
  audit.partial_invariant = audit.invariant;
  audit.invariant = null;
  const result = measureScope(registry, scope, () => true);
  assert.ok(result.partial.includes(audit.id));
  assert.ok(result.uncovered.includes(audit.id));
  assert.throws(() => requireFullScope(result), /incomplete:.*audit-chain-structure/);
  audit.invariant = audit.partial_invariant;
  assert.throws(() => measureScope(registry, scope, () => true), /invalid or already counted partial invariant/);
});

test("missing, ignored and similarly named Rust tests are not evidence", () => {
  const tests = ["tests::proof_against_rust"];
  for (const output of [
    "test result: ok. 0 passed; 0 failed",
    "test tests::proof_against_rust ... ignored",
    "test tests::proof_against_rust_other ... ok",
  ]) {
    assert.throws(() => requireRustPasses(output, tests), /did not execute successfully/);
  }
  requireRustPasses("test tests::proof_against_rust ... ok", tests);
});

test("legacy fallback or skipped pgTAP assertions cannot stand in for differential cases", () => {
  for (const output of [
    "1..0 # SKIP no database",
    "1..1\nok 1 - legacy only",
    "1..2\nok 1 - checked\nok 2 # SKIP no oracle",
    "1..2\nok 1 - checked\nnot ok 2 # TODO missing comparison",
  ]) {
    assert.throws(() => requirePostgresPlan(output, "test.sql", 2), /missing, reduced or skipped/);
  }
  requirePostgresPlan("1..2\nok 1 - checked\nok 2 - checked\n", "test.sql", 2);
});
