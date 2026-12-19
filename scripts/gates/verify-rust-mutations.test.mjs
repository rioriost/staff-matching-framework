import assert from "node:assert/strict";
import test from "node:test";
import { syntheticMutationEvidence } from "./rust-mutations-fixture.mjs";
import { verifyRustMutationEvidence } from "./verify-rust-mutations.mjs";

const PACKAGE = "staff-matching-solver";
const COMMIT = "1".repeat(40);
const evidence = (counts) => syntheticMutationEvidence(PACKAGE, COMMIT, counts);
const verify = (report) => verifyRustMutationEvidence(report, PACKAGE, COMMIT);

test("accepts exactly 90%, with test and build timeouts viable and build failures unviable", () => {
  const report = evidence({ caught: 18, missed: 0, timeout: 2, unviable: 3 });
  const buildTimeout = report.outcomes.outcomes.find(({ summary }) => summary === "Timeout");
  buildTimeout.phase_results = [{ ...buildTimeout.phase_results[0], process_status: "Timeout" }];
  assert.deepEqual(verify(report), {
    total_mutants: 23, caught: 18, missed: 0, timeout: 2, unviable: 3, viable: 20,
  });
});

test("rejects a score that rounds to 90%, and an entirely unviable run", () => {
  assert.throws(() => verify(evidence({ caught: 89, missed: 8, timeout: 2 })), /below 90%/);
  assert.throws(() => verify(evidence({ caught: 0, missed: 0, unviable: 3 })), /no viable mutations/);
});

test("requires a completed run of the pinned version, bound to the full candidate commit", () => {
  const report = evidence();
  assert.throws(() => verify({ ...report, commit: "2".repeat(40) }), /does not match the candidate commit/);
  assert.throws(() => verifyRustMutationEvidence(report, PACKAGE, COMMIT.slice(0, 7)), /full lowercase Git commit SHA/);
  assert.throws(() => verify({ ...report, outcomes: { ...report.outcomes, end_time: null } }), /end_time.*completed report/);
  assert.throws(() => verify({ ...report, outcomes: { ...report.outcomes, cargo_mutants_version: "27.1.1" } }),
    /cargo_mutants_version.*27\.1\.0/);
});

test("requires exactly one successful unmutated baseline, first", () => {
  const report = evidence();
  const rows = report.outcomes.outcomes;
  [rows[0], rows[1]] = [rows[1], rows[0]];
  assert.throws(() => verify(report), /successful unmutated baseline first/);
  [rows[0], rows[1]] = [rows[1], rows[0]];
  rows[0].phase_results[1].process_status = { Failure: 101 };
  assert.throws(() => verify(report), /successful unmutated baseline first/);
  rows[0].phase_results[1].process_status = "Success";
  rows[1] = rows[0];
  assert.throws(() => verify(report), /exactly one baseline/);
});

test("allows different replacements at the same coordinates, but not relabeled duplicate edits", () => {
  const report = evidence();
  const [, first, second] = report.outcomes.outcomes;
  const other = { ...structuredClone(first.scenario.Mutant), replacement: "true" };
  other.name = other.name.replace(/false$/, "true");
  second.scenario.Mutant = other;
  assert.equal(verify(report).caught, 9);
  other.replacement = "false";
  assert.throws(() => verify(report), /duplicate mutation identity/);
});

test("requires mutation entries to belong to the requested package and carry generator coordinates", () => {
  const report = evidence();
  const mutant = report.outcomes.outcomes[1].scenario.Mutant;
  mutant.package = "staff-matching-security-guard";
  assert.throws(() => verify(report), /package.*expected staff-matching-solver/);
  mutant.package = PACKAGE;
  mutant.span.start.column = 0;
  assert.throws(() => verify(report), /span\.start\.column.*safe integer/);
});

test("rejects unknown and phase-inconsistent mutant verdicts", () => {
  const report = evidence({ missed: 0, timeout: 1 });
  const [, caught] = report.outcomes.outcomes;
  caught.summary = "Success";
  assert.throws(() => verify(report), /unknown mutant verdict/);
  caught.summary = "CaughtMutant";
  caught.phase_results[1].process_status = "Success";
  assert.throws(() => verify(report), /verdict disagrees with its phase results/);
  caught.phase_results[1].process_status = { Failure: 0 };
  assert.throws(() => verify(report), /nonzero cargo failure exit code/);
  caught.phase_results[1].process_status = { Failure: 101 };
  const timeout = report.outcomes.outcomes.at(-1);
  timeout.summary = "Unviable";
  timeout.phase_results = [{ ...timeout.phase_results[0], process_status: "Timeout" }];
  report.outcomes.timeout = 0;
  report.outcomes.unviable = 1;
  assert.throws(() => verify(report), /verdict disagrees with its phase results/);
});

test("requires safe integer counts and recomputes the aggregate from every outcome", () => {
  const report = evidence();
  const withOutcomeFields = (fields) => ({ ...report, outcomes: { ...report.outcomes, ...fields } });
  for (const fields of [
    { total_mutants: 0 }, { caught: 9.5 }, { missed: -1 },
    { timeout: "0" }, { unviable: Number.MAX_SAFE_INTEGER + 1 },
  ]) {
    assert.throws(() => verify(withOutcomeFields(fields)), /safe integer/);
  }
  assert.throws(() => verify(withOutcomeFields({ total_mutants: 11 })), /exactly total_mutants/);
  assert.throws(() => verify(withOutcomeFields({ caught: 10, missed: 0 })), /reported count disagrees/);
  assert.throws(() => verify(withOutcomeFields({ success: 1 })), /no check-only mutant successes/);
});
