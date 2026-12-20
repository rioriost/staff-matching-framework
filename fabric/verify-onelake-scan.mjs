import { createHash } from "node:crypto";
import { realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { readBounded } from "../scripts/gates/read-regular-file.mjs";

export const maxOneLakeScanBytes = 64 * 1024 ** 2;
const fields = ["tableId", "deltaVersion", "schemaSha256", "partitionSha256", "rows"];
const scope = ["candidateRevision", "workspaceId", "lakehouseId"];
const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
const revision = /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/;
const digest = /^[0-9a-f]{64}$/;
const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });
const sha256 = (bytes) => createHash("sha256").update(bytes).digest("hex");
const matches = (value, pattern) => typeof value === "string" && pattern.test(value);
const count = (value) => Number.isSafeInteger(value) && value >= 0;

function requireCheck(condition, message) {
  if (!condition) throw new Error(message);
}

function requireFields(value, expected, context) {
  requireCheck(value && typeof value === "object" && !Array.isArray(value) &&
    Object.keys(value).length === expected.length && expected.every((field) => Object.hasOwn(value, field)),
  `${context}: missing or unexpected fields`);
}

function parseEvidence(bytes, scanned) {
  const label = scanned ? "Scan" : "Inventory";
  let input;
  let json;
  try {
    json = decoder.decode(bytes);
    input = JSON.parse(json);
  } catch (error) {
    if (!(error instanceof SyntaxError || error instanceof TypeError)) throw error;
    throw new Error(`${label}: invalid UTF-8 JSON`);
  }
  requireCheck(JSON.stringify(input) === (json.endsWith("\n") ? json.slice(0, -1) : json),
    `${label}: expected compact JSON without duplicate keys`);
  requireFields(input, ["schemaVersion", ...scope, "units", ...(scanned ? ["inventorySha256"] : [])], label);
  requireCheck(input.schemaVersion === 1 && matches(input.candidateRevision, revision) &&
    matches(input.workspaceId, uuid) && matches(input.lakehouseId, uuid) && Array.isArray(input.units),
  `${label}: invalid version, candidate, location or units`);
  return input;
}

const key = (unit) => `${unit.tableId}:${unit.partitionSha256 ?? "schema"}`;
const sameSnapshot = (first, second) => first.deltaVersion === second.deltaVersion &&
  first.schemaSha256 === second.schemaSha256;

function indexUnits(units, scanned) {
  const indexed = new Map();
  for (const [index, unit] of units.entries()) {
    const context = `${scanned ? "Scan" : "Inventory"} unit ${index + 1}`;
    requireFields(unit, scanned ? [...fields, "complete", "findings"] : fields, context);
    const schema = unit.partitionSha256 === null;
    requireCheck(matches(unit.tableId, uuid) && count(unit.deltaVersion) && matches(unit.schemaSha256, digest) &&
      (schema ? unit.rows === 0 : matches(unit.partitionSha256, digest) && count(unit.rows)),
    `${context}: invalid Delta snapshot, partition or row count`);
    const id = key(unit);
    requireCheck(!indexed.has(id), `${context}: duplicate unit`);
    if (scanned) {
      const categories = schema ? ["vaultDerivedColumns", "prohibitedColumns"] :
        ["names", "phoneNumbers", "emailAddresses", "streetAddresses"];
      requireFields(unit.findings, categories, `${context} findings`);
      requireCheck(unit.complete === true, `${context}: scan incomplete`);
      requireCheck(categories.every((name) => unit.findings[name] === 0), `${context}: nonzero or invalid finding count`);
    }
    indexed.set(id, unit);
  }
  return indexed;
}

export function verifyOneLakeScan(inventoryBytes, scanBytes) {
  const inventory = parseEvidence(inventoryBytes, false);
  const scan = parseEvidence(scanBytes, true);
  requireCheck(scan.inventorySha256 === sha256(inventoryBytes), "Scan does not bind the original inventory bytes");
  requireCheck(scope.every((field) => inventory[field] === scan[field]), "Scan and inventory scope differ");

  const expected = indexUnits(inventory.units, false);
  const actual = indexUnits(scan.units, true);
  requireCheck(inventory.units.some((unit) => unit.partitionSha256 !== null && unit.rows > 0),
    "Inventory contains no observed data rows");
  requireCheck(expected.size === actual.size, "Scan and inventory unit counts differ");

  let schemas = 0;
  for (const [id, unit] of expected) {
    const schema = expected.get(`${unit.tableId}:schema`);
    const observed = actual.get(id);
    requireCheck(schema && sameSnapshot(schema, unit), "Inventory unit has no matching Delta schema snapshot");
    requireCheck(observed && sameSnapshot(unit, observed) && observed.rows === unit.rows,
      "Scan is missing a matching unit, snapshot or row count");
    if (unit.partitionSha256 === null) schemas += 1;
  }
  const { candidateRevision, workspaceId, lakehouseId } = inventory;
  return { candidateRevision, workspaceId, lakehouseId, schemas, partitions: expected.size - schemas };
}

if (process.argv[1] && fileURLToPath(import.meta.url) === realpathSync(process.argv[1])) {
  try {
    const [inventory, scan, ...extra] = process.argv.slice(2);
    requireCheck(inventory && scan && extra.length === 0, "Usage: verify-onelake-scan.mjs INVENTORY.json SCAN.json");
    const { schemas, partitions } = verifyOneLakeScan(
      readBounded(inventory, maxOneLakeScanBytes, "OneLake inventory"), readBounded(scan, maxOneLakeScanBytes, "OneLake scan"));
    console.log(`[OK] G5-1 offline consistency: ${schemas} schemas and ${partitions} partitions; live provenance and G5 are not verified.`);
  } catch (error) {
    console.error(`[FAIL] OneLake scan evidence: ${error.message}`);
    process.exitCode = 1;
  }
}
