import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { requirePostgresPlan, requireRustPasses, validateCoverage } from "./verify-lean-coverage.mjs";

const loadRegistry = () => JSON.parse(readFileSync(new URL("../../contracts/invariants.json", import.meta.url)));

test("a kernel theorem missing from the registry fails coverage", () => {
  const registry = loadRegistry();
  const audited = new Map(registry.invariants.flatMap((entry) =>
    [entry.lean_theorem, ...entry.sub_theorems].map((theorem) => [theorem, entry.lean_module])));
  validateCoverage(registry, audited);
  audited.set("unmapped_release_theorem", "StaffMatchingSpec.TenancyAndPii");
  assert.throws(() => validateCoverage(registry, audited), /Unmapped Lean theorem/);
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
