import { readFileSync } from "node:fs";
import { verifySolverBenchmark } from "./g6-evidence-metrics.mjs";

try {
  const [, , file, commit] = process.argv;
  const report = JSON.parse(readFileSync(file, "utf8"));
  const p95 = verifySolverBenchmark(report, commit);
  console.log(`[PASS] G3-4 benchmark evidence for ${commit}: p95 ${p95} us, 8 logical CPUs reported.`);
} catch (error) {
  console.error(`[FAIL] ${error.message}`);
  process.exitCode = 1;
}
