import fs from "node:fs";
import path from "node:path";
import {
  assertCohortOracle,
  assertDeclaredCohortConstants,
  compileCohortPolicy,
} from "./analytics-cohort-policy.mjs";

const args = process.argv.slice(2);
if (args.length && !(args.length === 1 && args[0] === "--cohort-oracle")) {
  throw new Error("Usage: node fabric/verify-fabric-governance.mjs [--cohort-oracle < oracle.json]");
}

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

// 3. Recognize complete DAX definitions and their model/RLS context, then optionally run the Lean oracle.
const policy = compileCohortPolicy(modelBim);
const oraclePath = process.env.STAFFMATCH_ANALYTICS_COHORT_ORACLE_PATH;
const oracleSource = args.length ? 0 : oraclePath;
if (oracleSource !== undefined) {
  const oracle = JSON.parse(fs.readFileSync(oracleSource, "utf8"));
  const checked = assertCohortOracle(policy, oracle);
  console.log(`[OK] Analytics cohort source conformance: ${checked} Lean oracle cases against model.bim.`);
} else if (process.env.STAFFMATCH_REQUIRE_LEAN_ORACLES === "1") {
  throw new Error("Expected STAFFMATCH_ANALYTICS_COHORT_ORACLE_PATH or --cohort-oracle with Lean JSON on stdin");
}
assertDeclaredCohortConstants(policy);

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

console.log("[OK] Static Fabric configuration checks passed. No native DAX execution, deployed authorization, live OneLake data, or Copilot output was verified.");
