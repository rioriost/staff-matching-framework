import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import {
  assertAnalyticsProjections,
  assertCohortOracle,
  assertDeclaredCohortConstants,
  compileCohortPolicy,
} from "./analytics-cohort-policy.mjs";

const source = JSON.parse(readFileSync(new URL("semantic-model/model.bim", import.meta.url), "utf8"));
const mirror = JSON.parse(readFileSync(new URL("mirroring/horizondb-mirroring.json", import.meta.url), "utf8"));
const grounding = JSON.parse(readFileSync(new URL("copilot-iq/copilot-grounding.json", import.meta.url), "utf8"));
const firstMeasure = (bim) => bim.model.tables[0].measures[0];
const deltaMeasure = (bim) => bim.model.tables[0].measures[3];
const change = (getMeasure, from, to) => (bim) => {
  const measure = getMeasure(bim);
  assert.ok(measure.expression.includes(from), `Mutation target not found: ${from}`);
  measure.expression = measure.expression.replace(from, to);
};

for (const [name, mutate, error] of [
  ["missing observation conjunction", change(firstMeasure, "<> BLANK() &&", "<> BLANK() ||"), /Unsupported DAX/],
  ["non-distinct contributors", change(firstMeasure,
    "COUNTROWS(SUMMARIZE(ContributingRows, 'FactPlacements'[staff_id]))", "COUNTROWS(ContributingRows)"), /Unexpected DAX/],
  ["incorrect operator scope", change(firstMeasure,
    "'FactPlacements'[branch_id]", "'FactPlacements'[job_id]"), /Unsupported DAX/],
  ["overwritten fact context", change(firstMeasure,
    "KEEPFILTERS(TREATAS(Operators, 'FactPlacements'[tenant_id], 'FactPlacements'[branch_id], 'FactPlacements'[operator_id]))",
    "TREATAS(Operators, 'FactPlacements'[tenant_id], 'FactPlacements'[branch_id], 'FactPlacements'[operator_id])"), /Unexpected DAX/],
  ["retention delta's incomplete blank guard", change(deltaMeasure, "||", "&&"), /Unsupported DAX/],
  ["retention baseline drops branch keys", change(deltaMeasure, ", BranchKeys)", ")"), /Unexpected DAX/],
  ["ungoverned calculation at the end", change(firstMeasure, ", BLANK())", ", BLANK()) * 0"), /Unexpected DAX/],
  ["missing fact RLS", (bim) => { bim.model.roles[0].tablePermissions.shift(); }, /permission count/],
  ["tenant-only fact RLS", (bim) => {
    bim.model.roles[0].tablePermissions[0].filterExpression = "[tenant_id] = CUSTOMDATA()";
  }, /FactPlacements branch filter/],
  ["weakened dimension RLS", (bim) => {
    bim.model.roles[0].tablePermissions[1].filterExpression += " || 1 = 1";
  }, /Unexpected DAX/],
  ["extra bypass role", (bim) => { bim.model.roles.push({ name: "Unrestricted", modelPermission: "read" }); }, /role count/],
  ["unsupported model relationships", (bim) => { bim.model.relationships = []; }, /Unsupported BIM model member/],
]) {
  test(`rejects ${name}`, () => {
    const mutated = structuredClone(source);
    mutate(mutated);
    assert.throws(() => compileCohortPolicy(mutated), error);
  });
}

test("requires both branch-scoped mirror projections", () => {
  for (const table of ["FactPlacements", "DimOperator"]) {
    const unscopedMirror = structuredClone(mirror);
    const projection = unscopedMirror.mirroredTables.find(({ targetDeltaTable }) => targetDeltaTable === table);
    projection.includedColumns = projection.includedColumns.filter((column) => column !== "branch_id");
    assert.throws(() => assertAnalyticsProjections(unscopedMirror, source, grounding),
      /Missing scoped keys in mirror projection/);
  }
});

test("requires the golden comparison to group by branch and project only guarded measures", () => {
  for (const [from, to] of [
    ["'DimOperator'[branch_id], ", ""],
    ["[Retention Rate 6M %]", "'FactPlacements'[staff_id]"],
  ]) {
    const unscopedGrounding = structuredClone(grounding);
    const scenario = unscopedGrounding.goldenAnalyticalScenarios[0];
    scenario.exampleDaxQuery = scenario.exampleDaxQuery.replace(from, to);
    assert.throws(() => assertAnalyticsProjections(mirror, source, unscopedGrounding),
      /Unexpected DAX expression length in SCENARIO-OP-RETENTION-GAP-01/);
  }
});

test("rejects exclusion drift and reintroduction of sensitive mirror, model or grounding fields", () => {
  assertAnalyticsProjections(mirror, source, grounding);
  const missingExclusion = structuredClone(mirror);
  missingExclusion.securityPolicy.excludedColumnsGlobal =
    missingExclusion.securityPolicy.excludedColumnsGlobal.filter((name) => name !== "operator_name");
  assert.throws(() => assertAnalyticsProjections(missingExclusion, source, grounding), /Missing required mirror exclusion/);

  const unsafeMirror = structuredClone(mirror);
  unsafeMirror.mirroredTables.find(({ targetDeltaTable }) => targetDeltaTable === "DimOperator")
    .includedColumns.push("Operator_Name");
  assert.throws(() => assertAnalyticsProjections(unsafeMirror, source, grounding), /Prohibited or missing mirror projection: DimOperator/);

  const unsafeModel = structuredClone(source);
  unsafeModel.model.tables.find(({ name }) => name === "FactPlacements")
    .columns.push({ name: "EARLY_TERMINATION_REASON", dataType: "string" });
  assert.throws(() => assertAnalyticsProjections(mirror, unsafeModel, grounding), /Prohibited model projection: FactPlacements/);

  const unsafeGrounding = structuredClone(grounding);
  unsafeGrounding.goldenAnalyticalScenarios[0].exampleDaxQuery = unsafeGrounding.goldenAnalyticalScenarios[0]
    .exampleDaxQuery.replace("[operator_id]", "[ Operator_Name ]");
  assert.throws(() => assertAnalyticsProjections(mirror, source, unsafeGrounding), /Prohibited analytical example projection/);

  const unsafeSynonyms = structuredClone(grounding);
  unsafeSynonyms.linguisticSynonyms["オペレータ"].push("DimOperator[operator_name]");
  assert.throws(() => assertAnalyticsProjections(mirror, source, unsafeSynonyms), /Prohibited grounding synonym/);
});

test("checks source-derived threshold and scaling against expected results", () => {
  const baseline = compileCohortPolicy(source);
  assertDeclaredCohortConstants(baseline);
  const input = {
    tenant_id: "00000000-0000-0000-0000-000000000011",
    branch_id: "00000000-0000-0000-0000-000000000022",
    operator_id: "operator-a",
  };
  const placements = Array.from({ length: 5 }, (_, i) => ({
    ...input, staff_id: `staff-${i}`, retained_180d: 1,
    actual_commute_minutes: 0, actual_monthly_overtime_min: 2700,
  }));
  const blank = { "Retention Rate 6M %": null, "Avg Commute Minutes": null,
    "36 Agreement Utilization %": null, "Operator Retention Delta vs Branch Avg": null };
  const value = (numerator) => ({ numerator, denominator: 1 });
  const visible = { "Retention Rate 6M %": value(100), "Avg Commute Minutes": value(0),
    "36 Agreement Utilization %": value(100), "Operator Retention Delta vs Branch Avg": value(0) };
  const caseBase = { tenant_id: input.tenant_id, branch_id: input.branch_id, dimension: [input], selected_pairs: null };
  const oraclePath = process.env.STAFFMATCH_ANALYTICS_COHORT_ORACLE_PATH;
  const oracle = oraclePath ? JSON.parse(readFileSync(oraclePath, "utf8")) :
    { schema_version: 2, case_count: 2, cases: [
      { ...caseBase, name: "four", placements: placements.slice(0, 4), expected: blank },
      { ...caseBase, name: "five", placements, expected: visible },
    ] };

  assertCohortOracle(baseline, oracle);
  for (const [from, to] of [[">= 5", ">= 4"], [">= 5", ">= 6"], ["* 100.0", "* 99.0"]]) {
    const mutated = structuredClone(source);
    change(firstMeasure, from, to)(mutated);
    const compiled = compileCohortPolicy(mutated);
    assert.throws(() => assertCohortOracle(compiled, oracle), /Analytics oracle mismatch/);
  }
});
