import { createHash } from "node:crypto";
import { realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";

const factors = ["commute_support", "schedule_support", "reminder"];
const perCell = 200;
export const causalCaseIds = ["commute-dominates", "schedule-dominates", "no-effect"];
const rateShifts = [[14, 8, 0], [-8, 14, 0], [0, 0, 0]];

function cells(caseId) {
  const shifts = rateShifts[causalCaseIds.indexOf(caseId)];
  if (!shifts) throw new Error("Unknown causal fixture case");
  return Array.from({ length: 8 }, (_, mask) => {
    const assigned = factors.map((_, i) => (mask >> i) & 1);
    const rate = 50 + assigned.reduce((sum, active, i) => sum + active * shifts[i], 0);
    return { assigned, retained: rate * perCell / 100 };
  });
}

export function causalFixtureCsv(caseId) {
  const design = cells(caseId);
  const rows = Array.from({ length: 8 * perCell }, (_, i) => {
    // Interleave factorial cells and outcomes instead of emitting blocks of identical rows.
    const row = (613 * i + 177) % (8 * perCell);
    const { assigned, retained } = design[Math.floor(row / perCell)];
    return `trial-${i + 1},${assigned.join(",")},${Number(row % perCell < retained)}`;
  });
  return [`trial_id,${factors.join(",")},retained_180d`, ...rows].join("\n") + "\n";
}

export function causalContrast(factor, n, treated, control) {
  const pooled = treated + control;
  const difference = treated - control;
  const effectBp = Math.sign(difference) * Math.floor((10000 * Math.abs(difference) + n / 2) / n);
  // A conservative squared z cutoff (5.74) for the two-sided Bonferroni .05/3 test.
  const significant = pooled > 0 && pooled < 2 * n &&
    100 * difference ** 2 * 2 * n >= 574 * pooled * (2 * n - pooled);
  return { factor, effectBp, significant };
}

export function causalReference(caseId) {
  const csv = causalFixtureCsv(caseId);
  const rows = csv.trimEnd().split("\n").slice(1).map((row) => row.split(",").slice(1).map(Number));
  const effects = factors.map((factor, index) => {
    const treated = rows.filter((row) => row[index] === 1);
    const control = rows.filter((row) => row[index] === 0);
    const retained = (group) => group.reduce((count, row) => count + row[3], 0);
    return causalContrast(factor, treated.length, retained(treated), retained(control));
  });
  const topFactors = effects.filter(({ significant }) => significant).sort((a, b) =>
    Math.abs(b.effectBp) - Math.abs(a.effectBp)).slice(0, 2).map(({ factor }) => factor);
  return { effects, topFactors, fixtureSha256: createHash("sha256").update(csv).digest("hex") };
}

if (process.argv[1] && fileURLToPath(import.meta.url) === realpathSync(process.argv[1])) {
  const [caseId, ...extra] = process.argv.slice(2);
  if (!causalCaseIds.includes(caseId) || extra.length) {
    console.error(`Usage: node fabric/causal-retention-fixture.mjs ${causalCaseIds.join("|")}`);
    process.exitCode = 1;
  } else {
    process.stdout.write(causalFixtureCsv(caseId));
  }
}
