import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import test from "node:test";
import { verifyOneLakeScan } from "./verify-onelake-scan.mjs";

const bytes = (value) => Buffer.from(JSON.stringify(value));
const exampleScope = {
  schemaVersion: 1,
  candidateRevision: "a".repeat(40),
  workspaceId: "00000000-0000-0000-0000-000000000011",
  lakehouseId: "00000000-0000-0000-0000-000000000022",
};

function evidence(inventoryUnits, scanUnits) {
  const inventory = bytes({ ...exampleScope, units: inventoryUnits });
  const scan = { ...exampleScope, units: scanUnits, inventorySha256: createHash("sha256").update(inventory).digest("hex") };
  return { inventory, scan };
}

if (process.argv.includes("--lean-oracle")) {
  const { onelake_scan_cases: cases } = JSON.parse(readFileSync(0, "utf8"));
  assert.ok(Array.isArray(cases) && cases.some((item) => item.accepted === true) &&
    cases.some((item) => item.accepted === false), "Expected accepted and rejected Lean scan cases");
  for (const { name, inventory: expected, scan: observed, accepted } of cases) {
    const { inventory, scan } = evidence(expected, observed);
    assert.equal(typeof accepted, "boolean", name);
    if (accepted) assert.doesNotThrow(() => verifyOneLakeScan(inventory, bytes(scan)), name);
    else assert.throws(() => verifyOneLakeScan(inventory, bytes(scan)), undefined, name);
  }
  console.log(`[OK] OneLake scan evidence completeness: ${cases.length} Lean oracle cases.`);
} else {
  const schema = {
    tableId: "00000000-0000-0000-0000-000000000001", deltaVersion: 7,
    schemaSha256: "a".repeat(64), partitionSha256: null, rows: 0,
  };
  const partition = { ...schema, partitionSha256: "b".repeat(64), rows: 12 };
  const schemaScan = { ...schema, complete: true, findings: { vaultDerivedColumns: 0, prohibitedColumns: 0 } };
  const partitionScan = {
    ...partition, complete: true, findings: { names: 0, phoneNumbers: 0, emailAddresses: 0, streetAddresses: 0 },
  };
  const fixture = () => evidence([schema, partition], structuredClone([schemaScan, partitionScan]));

  test("checks schema and partition observations independently and accepts a reordered scan", () => {
    const { inventory, scan } = fixture();
    scan.units.reverse();
    const { candidateRevision, workspaceId, lakehouseId } = exampleScope;
    assert.deepEqual(verifyOneLakeScan(inventory, bytes(scan)),
      { candidateRevision, workspaceId, lakehouseId, schemas: 1, partitions: 1 });
  });

  test("rejects inventory byte changes and scan metadata from another lakehouse or revision", () => {
    const { inventory, scan } = fixture();
    const modified = Buffer.concat([inventory, Buffer.from("\n")]);
    assert.throws(() => verifyOneLakeScan(modified, bytes(scan)), /original inventory bytes/);
    for (const field of ["candidateRevision", "workspaceId", "lakehouseId"]) {
      assert.throws(() => verifyOneLakeScan(inventory, bytes({ ...scan, [field]: scan[field].replace(/.$/, "0") })),
        /scope differ/);
    }
  });

  test("rejects duplicate JSON fields even when the scan would otherwise match", () => {
    const { inventory, scan } = fixture();
    const ambiguous = JSON.stringify(scan).replace('"complete":true', '"complete":false,"complete":true');
    assert.throws(() => verifyOneLakeScan(inventory, Buffer.from(ambiguous)), /duplicate keys/);
  });

  test("rejects missing detection categories and malformed or nonzero counters without exposing values", () => {
    const { inventory, scan } = fixture();
    for (const unit of scan.units) {
      const original = unit.findings;
      for (const category of Object.keys(original)) {
        unit.findings = { ...original, [category]: "confidential-text" };
        assert.throws(() => verifyOneLakeScan(inventory, bytes(scan)), /^Error: Scan unit [12]: nonzero or invalid finding count$/);
        unit.findings = { ...original, [category]: 1 };
        assert.throws(() => verifyOneLakeScan(inventory, bytes(scan)), /nonzero or invalid finding count/);
        unit.findings = { ...original };
        delete unit.findings[category];
        assert.throws(() => verifyOneLakeScan(inventory, bytes(scan)), /findings: missing or unexpected fields/);
        unit.findings = original;
      }
    }
  });
}
