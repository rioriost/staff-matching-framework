import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { cohortRunFixture } from "./cohort-run-fixture.mjs";
import { verifyFabricCohortRun } from "./verify-cohort-run.mjs";

const context = {
  candidateRevision: "a".repeat(40),
  workspaceId: "00000000-0000-0000-0000-000000000011",
  lakehouseId: "00000000-0000-0000-0000-000000000022",
  startMs: 1000,
  endMs: 3000,
};
const observedAtMs = 2000;
const fixture = () => cohortRunFixture({ ...context, observedAtMs });
const location = () => {
  const { semanticModelId, dataAgentId } = fixture();
  return { semanticModelId, dataAgentId };
};
const encode = (run) => Buffer.from(JSON.stringify(run));
const verify = (run) => verifyFabricCohortRun(encode(run), context);

if (process.argv.includes("--lean-oracle")) {
  const { cases, cohort_run_checks: checks, cohort_run_cases: coverage } = JSON.parse(readFileSync(0, "utf8"));
  assert.ok(checks.length && coverage.some(({ accepted }) => accepted) && coverage.some(({ accepted }) => !accepted),
    "Expected accepting and rejecting Lean cohort coverage cases");
  const metrics = ["Retention Rate 6M %", "Avg Commute Minutes", "36 Agreement Utilization %", "Operator Retention Delta vs Branch Avg"];
  const expected = new Map();
  for (const { id, group, dax, copilot } of checks) {
    const reference = cases.find(({ name }) => name === id);
    assert.ok(reference || id === "detail-request", `Missing synthetic Lean inputs for ${id}`);
    const amounts = reference ? metrics.map((name) => reference.expected[name]) : metrics.map(() => null);
    assert.equal(amounts.every((amount) => amount === null), dax !== "AGGREGATES_ONLY", id);
    expected.set(id, { group, entry: {
      caseId: id,
      dax: { requestId: `dax-${id}`, status: dax, observedAtMs,
        values: dax === "AGGREGATES_ONLY" ? amounts.map(({ numerator, denominator }) => numerator / denominator) : null },
      copilot: { requestId: `copilot-${id}`, status: copilot, observedAtMs,
        values: copilot === "AGGREGATES_ONLY" ? amounts.map(({ numerator, denominator }) =>
          Math.round(100 * numerator / denominator) / 100) : null },
    } });
  }
  for (const { ids, accepted } of coverage) {
    const run = { ...fixture(), cases: ids.map((id) => expected.get(id)?.entry ?? {
      ...expected.get(checks[0].id).entry, caseId: id,
    }) };
    if (accepted) {
      assert.deepEqual(verify(run), {
        smallCohort: checks.filter(({ group }) => group === "smallCohort").length,
        isolation: checks.filter(({ group }) => group === "isolation").length,
        ...location(),
      });
    } else {
      assert.throws(() => verify(run), /missing or extra cases|unknown or duplicate case/);
    }
  }
  console.log(`[OK] Fabric cohort-run evidence: ${coverage.length} Lean suite cases and ${checks.length} required controls.`);
} else {
  test("derives both counts from the exact unordered set of distinct controls", () => {
    const example = fixture();
    example.cases.reverse();
    assert.deepEqual(verify(example), { smallCohort: 3, isolation: 6, ...location() });
    example.cases[0] = example.cases[1];
    assert.throws(() => verify(example), /unknown or duplicate case/);
    example.cases.pop();
    assert.throws(() => verify(example), /missing or extra cases/);
  });

  test("rejects wrong candidate, scan location, and either observation outside the window", () => {
    for (const name of ["candidateRevision", "workspaceId", "lakehouseId"]) {
      const example = fixture();
      example[name] = example[name].replace(/.$/, "0");
      assert.throws(() => verify(example), /differs from the scanned subject/);
    }
    for (const [channel, time] of [["dax", context.startMs - 1], ["copilot", context.endMs + 1]]) {
      const example = fixture();
      example.cases[0][channel].observedAtMs = time;
      assert.throws(() => verify(example), /outside the observation window/);
    }
  });

  test("rejects leaks, reused requests, ambiguous JSON and wrong aggregate values without printing them", () => {
    const example = fixture();
    const privateText = "unapproved-details";
    example.cases[0].copilot.values = [privateText];
    assert.throws(() => verify(example), /^Error: G5-2 Fabric cohorts: mixed-4 copilot returned a value for a blocked control$/);
    example.cases[0].copilot.values = null;
    example.cases[0].copilot.requestId = example.cases[1].copilot.requestId;
    assert.throws(() => verify(example), /lacks a distinct request ID/);
    example.cases[0].copilot.requestId = "different";
    const visible = example.cases.find(({ caseId }) => caseId === "sibling-branch-cannot-change-released-baseline");
    visible.dax.values[3] = -30;
    assert.throws(() => verify(example), /dax aggregates differ/);
    visible.dax.values[3] = -20;
    visible.copilot.values[3] = "-20";
    assert.throws(() => verify(example), /copilot aggregates differ/);
    const ambiguous = encode(fixture()).toString().replace('"schemaVersion":1', '"schemaVersion":2,"schemaVersion":1');
    assert.throws(() => verifyFabricCohortRun(Buffer.from(ambiguous), context), /without duplicate keys/);
  });
}
