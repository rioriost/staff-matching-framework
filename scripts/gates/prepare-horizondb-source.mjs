import { createHash } from "node:crypto";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { verifyHorizonDb } from "./g6-evidence-metrics.mjs";
import { readBounded } from "./read-regular-file.mjs";
import { maxHorizonDbSourceBytes, verifyHorizonDbSource } from "./verify-horizondb-source.mjs";

const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

function readText(path, maximum, label) {
  const bytes = readBounded(path, maximum, label);
  try {
    return decoder.decode(bytes);
  } catch {
    throw new Error(`${label}: invalid UTF-8`);
  }
}

function sameJsonTokens(text, compact) {
  let quoted = false;
  let escaped = false;
  let next = 0;
  for (const ch of text) {
    if (!quoted && (ch === " " || ch === "\t" || ch === "\n" || ch === "\r")) continue;
    if (!compact.startsWith(ch, next)) return false;
    next += ch.length;
    if (escaped) escaped = false;
    else if (quoted && ch === "\\") escaped = true;
    else if (ch === '"') quoted = !quoted;
  }
  return next === compact.length;
}

function readJson(path, maximum, label) {
  const text = readText(path, maximum, label);
  let json;
  try {
    json = JSON.parse(text);
  } catch {
    throw new Error(`${label}: invalid JSON`);
  }
  // Accept indentation, but do not silently collapse duplicate keys or change number or string tokens.
  if (!sameJsonTokens(text, JSON.stringify(json))) {
    throw new Error(`${label}: JSON must match compact serialization after removing insignificant whitespace`);
  }
  return json;
}

try {
  const args = process.argv.slice(2);
  if (args.length !== 6 || args.some((arg) => !arg)) {
    throw new Error("Usage: node scripts/gates/prepare-horizondb-source.mjs OBSERVATIONS_JSON CLUSTER_JSON CONNECTION_JSON ENDPOINT_JSON OPERATIONS_TXT SOURCES_DIR");
  }
  const [observations, cluster, connection, endpoint, operations, directory] = args;
  const horizon = readJson(observations, 64 * 1024 ** 2, "G6 observations")?.metrics?.horizondb;
  if (!horizon || typeof horizon !== "object" || Array.isArray(horizon) || Object.hasOwn(horizon, "source_sha256")) {
    throw new Error("G6 observations must contain an unsigned metrics.horizondb object without source_sha256");
  }
  const source = Buffer.from(JSON.stringify({
    cluster: readJson(cluster, maxHorizonDbSourceBytes, "HorizonDB cluster ARM response"),
    private_endpoint_connection: readJson(connection, maxHorizonDbSourceBytes, "HorizonDB connection ARM response"),
    private_endpoint: readJson(endpoint, maxHorizonDbSourceBytes, "HorizonDB endpoint ARM response"),
    operations: readText(operations, maxHorizonDbSourceBytes, "HorizonDB operations notes"),
  }));
  if (source.length > maxHorizonDbSourceBytes) {
    throw new Error("HorizonDB source exceeds the G6 size limit");
  }
  const source_sha256 = createHash("sha256").update(source).digest("hex");
  verifyHorizonDb({ horizondb: { ...horizon, source_sha256 } });
  verifyHorizonDbSource(source, horizon);
  writeFileSync(join(directory, "horizondb.evidence"), source, { flag: "wx", mode: 0o600 });
  console.error("[UNSIGNED] HorizonDB source prepared. Azure provenance, live operations, and release admission were not verified.");
} catch (error) {
  console.error(`[FAIL] ${error.message}`);
  process.exitCode = 1;
}
