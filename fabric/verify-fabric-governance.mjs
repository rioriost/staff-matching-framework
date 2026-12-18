import fs from "node:fs";
import path from "node:path";

const baseDir = import.meta.dirname;
const mirroring = JSON.parse(
  fs.readFileSync(path.join(baseDir, "mirroring/horizondb-mirroring.json"), "utf8")
);
const modelBim = JSON.parse(
  fs.readFileSync(path.join(baseDir, "semantic-model/model.bim"), "utf8")
);
const copilotIq = JSON.parse(
  fs.readFileSync(path.join(baseDir, "copilot-iq/copilot-grounding.json"), "utf8")
);

// 1. Verify mandatory tags on Fabric mirroring config
if (
  mirroring.mandatoryGovernanceTags?.SecurityControl !== "Ignore" ||
  mirroring.mandatoryGovernanceTags?.CostControl !== "Ignore"
) {
  throw new Error("Missing SecurityControl=Ignore or CostControl=Ignore in horizondb-mirroring.json");
}

// 2. Check configured vault and column exclusions, not mirrored data.
const forbiddenCols = new Set(mirroring.securityPolicy.excludedColumnsGlobal);
for (const table of mirroring.mirroredTables) {
  if (["pii_vault", "tenant_pii_vault"].includes(table.sourceSchema.toLowerCase())) {
    throw new Error(`PII vault schema "${table.sourceSchema}" configured as a mirroring source`);
  }
  for (const col of table.includedColumns) {
    if (forbiddenCols.has(col)) {
      throw new Error(`Forbidden PII column "${col}" found in mirrored table ${table.targetDeltaTable}`);
    }
  }
}

// 3. Inspect DAX guard references and tenant filters without evaluating either.
const factTable = modelBim.model.tables.find((t) => t.name === "FactPlacements");
if (!factTable) {
  throw new Error("Missing FactPlacements in model.bim");
}
const measures = new Map(
  factTable.measures.map(({ name, expression }) => [name, expression.replace(/\s+/g, " ").trim()])
);
const measuresByInput = [
  ["Retention Rate 6M %", "retained_180d", "'FactPlacements'[retained_180d] IN { 0, 1 }"],
  ["Avg Commute Minutes", "actual_commute_minutes", "NOT(ISBLANK('FactPlacements'[actual_commute_minutes]))"],
  ["36 Agreement Utilization %", "actual_monthly_overtime_min", "NOT(ISBLANK('FactPlacements'[actual_monthly_overtime_min]))"],
];
for (const [name, field, observedValue] of measuresByInput) {
  const expression = measures.get(name);
  if (!expression?.includes("SUMMARIZE('DimOperator', 'DimOperator'[tenant_id], 'DimOperator'[operator_id])")
    || !expression.includes("KEEPFILTERS(TREATAS(Operators, 'FactPlacements'[tenant_id], 'FactPlacements'[operator_id]))")
    || !expression.includes("'FactPlacements'[staff_id] <> BLANK()")
    || !expression.includes(observedValue)
    || !expression.includes("ContributingStaff = COUNTROWS(SUMMARIZE(ContributingRows, 'FactPlacements'[staff_id]))")
    || !expression.includes("RETURN IF(ContributingStaff >= 5,")
    || !expression.includes(`AVERAGEX(ContributingRows, 'FactPlacements'[${field}])`)
    || !expression.endsWith(", BLANK())")) {
    throw new Error(`Measure "${name}" is missing the scoped, distinct-contributor guard`);
  }
}
const retentionDelta = measures.get("Operator Retention Delta vs Tenant Avg");
if (!retentionDelta?.includes("VAR OpRet = [Retention Rate 6M %]")
  || !retentionDelta.includes("VAR Tenants = VALUES('DimOperator'[tenant_id])")
  || !retentionDelta.includes("VAR TenantRet = CALCULATE([Retention Rate 6M %], REMOVEFILTERS('DimOperator'), Tenants)")
  || !retentionDelta.includes("RETURN IF(ISBLANK(OpRet) || ISBLANK(TenantRet), BLANK(), OpRet - TenantRet)")) {
  throw new Error("Retention difference must use guarded rates within the same tenant scope");
}
if (factTable.measures.length !== measuresByInput.length + 1) {
  throw new Error("Unexpected FactPlacements measure; only guarded aggregates may be declared");
}
const rlsRole = modelBim.model.roles.find((r) => r.name === "TenantIsolatedAnalyticsReader");
if (rlsRole?.modelPermission !== "read") {
  throw new Error("Missing TenantIsolatedAnalyticsReader RLS role in model.bim");
}
for (const table of modelBim.model.tables) {
  const permissions = rlsRole.tablePermissions.filter((p) => p.name === table.name);
  if (permissions.length !== 1 || !/^\s*\[tenant_id\]\s*=\s*CUSTOMDATA\(\s*\)\s*$/i.test(permissions[0].filterExpression)) {
    throw new Error(`Missing the expected tenant filter for "${table.name}" in model.bim`);
  }
}

// 4. Verify Operator A vs Operator B golden scenario in copilot-grounding.json
const golden = copilotIq.goldenAnalyticalScenarios.find(
  (s) => s.scenarioId === "SCENARIO-OP-RETENTION-GAP-01"
);
if (!golden || !golden.naturalLanguagePromptJa.includes("オペレータAとオペレータB")) {
  throw new Error("Missing Operator A vs Operator B retention scenario in copilot-grounding.json");
}
if (typeof golden.exampleDaxQuery !== "string"
  || /\[\s*Cohort Size\s*\]|\b(?:COUNTROWS|DISTINCTCOUNT(?:NOBLANK)?)\s*\(/i.test(golden.exampleDaxQuery)) {
  throw new Error("The Copilot example must not project a raw cohort count");
}

console.log("[OK] Static Fabric configuration checks passed. No live OneLake data, tenant isolation, cohort suppression, or Copilot output was verified.");
