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
for (const m of factTable.measures) {
  if (m.name !== "Cohort Size" && !m.expression.includes("[Cohort Size] >= 5") && !m.expression.includes("[Retention Rate 6M %]")) {
    throw new Error(`Measure "${m.name}" is missing K-anonymity guard ([Cohort Size] >= 5)`);
  }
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

console.log("[OK] Static Fabric configuration checks passed. No live OneLake data, tenant isolation, cohort suppression, or Copilot output was verified.");
