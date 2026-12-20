import { writeFileSync } from "node:fs";
import { basename, join } from "node:path";
import { readBounded } from "./read-regular-file.mjs";
import { deriveLoadSource, encodeLoadSource, maxLoadSourceBytes, readLoadText,
  requireSuccessfulLoadSamples } from "./verify-load-source.mjs";

try {
  const [sourceRun, directory, ...paths] = process.argv.slice(2);
  if (!sourceRun || !directory || !paths.length || paths.length % 2 !== 0) {
    throw new Error("Usage: node scripts/gates/prepare-load-source.mjs SOURCE_RUN SOURCES_DIR ENGINE_CSV WORKER_LOG [ENGINE_CSV WORKER_LOG ...]");
  }
  let remaining = maxLoadSourceBytes;
  const read = (path, label, options) => {
    const input = readBounded(path, remaining, `load engine ${label}`, options);
    remaining -= input.length;
    return readLoadText(input, label);
  };
  const engines = [];
  for (let i = 0; i < paths.length; i += 2) {
    engines.push({ name: basename(paths[i]), csv: read(paths[i], "CSV"),
      worker_log: read(paths[i + 1], "worker log", { allowEmpty: true }) });
  }
  engines.sort((a, b) => a.name < b.name ? -1 : a.name > b.name ? 1 : 0);
  const bytes = encodeLoadSource(sourceRun, engines);
  const metrics = deriveLoadSource(bytes);
  requireSuccessfulLoadSamples(metrics);
  writeFileSync(join(directory, "load.evidence"), bytes, { flag: "wx", mode: 0o600 });
  const { requests, errors, search_samples_us, batch_samples_us, batch_items } = metrics;
  process.stdout.write(`${JSON.stringify({ requests, errors, search_samples_us, batch_samples_us, batch_items })}\n`);
  console.error("[UNSIGNED] Azure Load Testing exports packaged. Check their completeness, provenance, and workload separately.");
} catch (error) {
  console.error(`[FAIL] ${error.message}`);
  process.exitCode = 1;
}
