import { writeFileSync } from "node:fs";
import { basename, join } from "node:path";
import { readBounded } from "./read-regular-file.mjs";
import { deriveLoadSource, encodeLoadSource, maxLoadSourceBytes, readLoadCsv } from "./verify-load-source.mjs";

try {
  const [sourceRun, directory, ...paths] = process.argv.slice(2);
  if (!sourceRun || !directory || !paths.length) {
    throw new Error("Usage: node scripts/gates/prepare-load-source.mjs SOURCE_RUN SOURCES_DIR ENGINE_CSV...");
  }
  let remaining = maxLoadSourceBytes;
  const engines = paths.map((path) => {
    const input = readBounded(path, remaining, "load engine CSV");
    remaining -= input.length;
    return { name: basename(path), csv: readLoadCsv(input) };
  }).sort((a, b) => a.name < b.name ? -1 : a.name > b.name ? 1 : 0);
  const bytes = encodeLoadSource(sourceRun, engines);
  const metrics = deriveLoadSource(bytes);
  if (metrics.evaluation_samples === 0) throw new Error("G6 load source: missing evaluation samples");
  writeFileSync(join(directory, "load.evidence"), bytes, { flag: "wx", mode: 0o600 });
  const { requests, errors, search_samples_us, batch_samples_us } = metrics;
  process.stdout.write(`${JSON.stringify({ requests, errors, search_samples_us, batch_samples_us })}\n`);
  console.error("[UNSIGNED] Azure Load Testing exports packaged. Check their completeness, provenance, and workload separately.");
} catch (error) {
  console.error(`[FAIL] ${error.message}`);
  process.exitCode = 1;
}
