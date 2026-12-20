import fs from "node:fs";
import path from "node:path";
import {
  assertAnalyticsProjectionOracle,
  assertAnalyticsProjections,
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

if (
  mirroring.mandatoryGovernanceTags?.SecurityControl !== "Ignore" ||
  mirroring.mandatoryGovernanceTags?.CostControl !== "Ignore"
) {
  throw new Error("Missing SecurityControl=Ignore or CostControl=Ignore in horizondb-mirroring.json");
}

assertAnalyticsProjections(mirroring, modelBim, copilotIq);

const policy = compileCohortPolicy(modelBim);
const oraclePath = process.env.STAFFMATCH_ANALYTICS_COHORT_ORACLE_PATH;
const oracleSource = args.length ? 0 : oraclePath;
if (oracleSource !== undefined) {
  const oracle = JSON.parse(fs.readFileSync(oracleSource, "utf8"));
  assertAnalyticsProjectionOracle(oracle);
  const checked = assertCohortOracle(policy, oracle);
  console.log(`[OK] Analytics cohort source conformance: ${checked} Lean oracle cases against model.bim.`);
} else if (process.env.STAFFMATCH_REQUIRE_LEAN_ORACLES === "1") {
  throw new Error("Expected STAFFMATCH_ANALYTICS_COHORT_ORACLE_PATH or --cohort-oracle with Lean JSON on stdin");
}
assertDeclaredCohortConstants(policy);

console.log("[OK] Static Fabric configuration checks passed. No native DAX execution, deployed authorization, live OneLake data, or Copilot output was verified.");
