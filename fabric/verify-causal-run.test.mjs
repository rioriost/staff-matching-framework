import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { causalContrast, causalFixtureCsv, causalReference } from "./causal-retention-fixture.mjs";
import { causalRunFixture } from "./causal-run-fixture.mjs";
import { verifyFabricCausalRun } from "./verify-causal-run.mjs";

const context = {
  candidateRevision: "a".repeat(40),
  workspaceId: "00000000-0000-0000-0000-000000000011",
  lakehouseId: "00000000-0000-0000-0000-000000000022",
  semanticModelId: "00000000-0000-0000-0000-000000000033",
  dataAgentId: "00000000-0000-0000-0000-000000000044",
  startMs: 1000,
  endMs: 3000,
};
const fixture = () => causalRunFixture({ ...context, observedAtMs: 2000 });
const verify = (run) => verifyFabricCausalRun(Buffer.from(JSON.stringify(run)), context);

if (process.argv.includes("--lean-oracle")) {
  const {
    causal_contrast_cases: contrasts, causal_run_cases: cases, causal_case_sets: caseSets,
  } = JSON.parse(readFileSync(0, "utf8"));
  assert.ok(contrasts.some(({ expected }) => expected.significant) && contrasts.some(({ expected }) => !expected.significant));
  for (const { treated, control, expected } of contrasts) {
    assert.deepEqual(causalContrast(expected.factor, 800, treated, control), expected);
  }
  let checked = contrasts.length;
  for (const { id, expected, top, runs } of cases) {
    const reference = causalReference(id);
    assert.deepEqual(reference.effects, expected, id);
    assert.deepEqual(reference.topFactors, top, id);
    assert.ok(runs.some(({ accepted }) => accepted) && runs.some(({ accepted }) => !accepted), id);
    for (const { accepted, ...observed } of runs) {
      const run = fixture();
      Object.assign(run.cases.find(({ caseId }) => caseId === id), observed);
      if (accepted) assert.equal(verify(run), cases.length, id);
      else assert.throws(() => verify(run), /^Error: G5-3 Fabric causal:/, id);
      checked++;
    }
  }
  assert.ok(caseSets.some(({ accepted }) => accepted) && caseSets.some(({ accepted }) => !accepted));
  for (const { ids, accepted } of caseSets) {
    const run = fixture();
    run.cases = ids.map((caseId, index) => ({
      ...(run.cases.find((entry) => entry.caseId === caseId) ?? run.cases[0]), caseId, requestId: `set-${index}`,
    }));
    if (accepted) assert.equal(verify(run), cases.length);
    else assert.throws(() => verify(run), /missing or extra cases|unknown or duplicate case/);
    checked++;
  }
  console.log(`[OK] Fabric causal-run evidence: ${checked} Lean oracle cases.`);
} else {
  test("exports balanced factorial cells with unique trial IDs and switches the signed effects between controls", () => {
    for (const [id, effects] of [
      ["commute-dominates", [1400, 800, 0]], ["schedule-dominates", [-800, 1400, 0]], ["no-effect", [0, 0, 0]],
    ]) {
      const [, ...rows] = causalFixtureCsv(id).trimEnd().split("\n");
      const counts = new Map();
      const ids = new Set();
      for (const row of rows) {
        const [trial, a, b, c, retained] = row.split(",");
        assert.ok(/^[01]$/.test(retained));
        ids.add(trial);
        const cell = a + b + c;
        counts.set(cell, (counts.get(cell) ?? 0) + 1);
      }
      assert.equal(ids.size, 1600);
      assert.deepEqual([...counts.keys()].sort(), ["000", "001", "010", "011", "100", "101", "110", "111"]);
      assert.ok([...counts.values()].every((n) => n === 200));
      assert.deepEqual(causalReference(id).effects.map(({ effectBp }) => effectBp), effects);
    }
  });

  test("rejects a replaced fixture, scope drift, duplicate requests, or stale response", () => {
    assert.equal(verify(fixture()), 3);
    const changes = [
      [(run) => { run.cases[0].fixtureSha256 = run.cases[1].fixtureSha256; }, /reference fixture bytes/],
      [(run) => { run.dataAgentId = run.semanticModelId; }, /differs from the cohort run/],
      [(run) => { run.cases[0].requestId = run.cases[1].requestId; }, /distinct request ID/],
      [(run) => { run.cases[0].observedAtMs = context.startMs - 1; }, /outside the observation window/],
      [(run) => { run.cases.pop(); }, /missing or extra cases/],
    ];
    for (const [change, reason] of changes) {
      const run = fixture();
      change(run);
      assert.throws(() => verify(run), reason);
    }
  });
}
