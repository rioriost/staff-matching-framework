import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const script = fileURLToPath(new URL("collect-recovery-inventory.mjs", import.meta.url));
const tenantA = "00000000-0000-0000-0000-00000000001a";
const tenantB = "00000000-0000-0000-0000-00000000001b";
const runA = "00000000-0000-0000-0000-00000000002a";
const runB = "00000000-0000-0000-0000-00000000002b";
const scope = { tenant_id: tenantA, recovery_id: runA, placement_generation: 2 };
const id = "00000000-0000-0000-0000-00000000003a";
const other = "00000000-0000-0000-0000-00000000003b";
const uri = "https://restore.invalid/contracts/%e6%a1%88.pdf?versionid=2026-01-01T00:00:00.1234567Z";
const entry = { contract_id: id, uri, file: "docs/archived.pdf" };
const pdf = Buffer.from([0, 255, 37, 80, 68, 70, 13, 10]);
const manifest = (source, documents = [], fields = scope) => ({ ...fields, source, complete: true, documents });

function fixture(t) {
  const root = mkdtempSync(join(tmpdir(), "staffmatch-recovery-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  for (const provider of ["blob", "onelake"]) {
    mkdirSync(join(root, provider, "docs"), { recursive: true });
    writeFileSync(join(root, provider, entry.file), pdf);
  }
  const run = (blob, onelake, requested = scope) => {
    for (const [name, data] of Object.entries({ blob, onelake })) {
      writeFileSync(join(root, name, "manifest.json"), typeof data === "string" ? data : `${JSON.stringify(data)}\n`);
    }
    const result = spawnSync(process.execPath, [script, requested.tenant_id, requested.recovery_id,
      String(requested.placement_generation), "blob/manifest.json", "onelake/manifest.json"],
    { cwd: root, encoding: "utf8", timeout: 10_000 });
    assert.ifError(result.error);
    return result;
  };
  return { run, root };
}

test("hashes the exact reference and binary bytes, and emits only database inventory fields", (t) => {
  const { run } = fixture(t);
  const secondary = { ...entry, contract_id: other, uri: "https://restore.invalid/contracts/same.pdf" };
  const result = run(manifest("blob", [secondary, { ...entry, contract_id: id.toUpperCase() }]),
    manifest("onelake", [entry]));
  assert.equal(result.status, 0, result.stderr);
  const expected = { contract_id: id, fingerprint: "3456472bb0ba65d96713a4215f1fe467944c9b2ffc26205b6efc6d7901570d48" };
  assert.deepEqual(JSON.parse(result.stdout), {
    blob: { ...scope, complete: true, documents: [expected, {
      contract_id: other, fingerprint: "3f9e2f61abb6bfe339e695c278c5605f1bf5a946d7288737d00cb1694facf8a8",
    }] },
    onelake: { ...scope, complete: true, documents: [expected] },
  });
});

test("does not emit either inventory if one source is ambiguous, swapped or incomplete", (t) => {
  const { run } = fixture(t);
  const good = manifest("onelake", [entry]);
  for (const [bad, error] of [
    [manifest("blob"), /explicitly complete onelake snapshot/],
    [{ ...good, complete: false }, /explicitly complete/],
    [`{"complete":false,${JSON.stringify(good).slice(1)}`, /without duplicate keys/],
    [manifest("onelake", [entry, { ...entry, contract_id: id.toUpperCase() }]), /duplicate contract identity/],
  ]) {
    const result = run(manifest("blob"), bad);
    assert.equal(result.status, 1);
    assert.equal(result.stdout, "");
    assert.match(result.stderr, error);
  }
});

test("does not substitute missing or external files or reveal credentials in errors", (t) => {
  const { run, root } = fixture(t);
  symlinkSync(join(root, "blob", "docs"), join(root, "onelake", "outside"), "dir");
  for (const [bad, error] of [
    [{ ...entry, file: "docs/missing.pdf" }, /ENOENT/],
    [{ ...entry, file: "docs" }, /bounded regular file/],
    [{ ...entry, file: "../blob/docs/archived.pdf" }, /relative snapshot file path/],
    [{ ...entry, file: "outside/archived.pdf" }, /symlinks/],
    [{ ...entry, uri: "https://restore.invalid/file.pdf?sig=DO_NOT_LOG" }, /credential-free/],
  ]) {
    const result = run(manifest("blob", [entry]), manifest("onelake", [bad]));
    assert.equal(result.status, 1);
    assert.equal(result.stdout, "");
    assert.match(result.stderr, error);
    assert.doesNotMatch(result.stderr, /DO_NOT_LOG/);
  }
});

if (process.argv[2] === "--lean-oracle") test("matches Lean collection cases before the database placement check", (t) => {
  const { admission } = JSON.parse(readFileSync(0, "utf8"));
  const { run } = fixture(t);
  const identities = { "tenant-a": tenantA, "tenant-b": tenantB, "run-a": runA, "run-b": runB };
  const fields = (s) => ({
    tenant_id: identities[s.tenant_id], recovery_id: identities[s.recovery_id], placement_generation: s.generation,
  });
  const input = (source, row) => ({
    ...manifest(source, row.validated ? [entry] : [{ ...entry, file: "docs/missing.pdf" }], fields(row)),
    complete: row.complete,
  });
  const cases = admission.filter((c) => c.scope.generation === 0 || c.local_generation === c.scope.generation);
  assert.equal(cases.length, 13);
  for (const c of cases) {
    const result = run(input("blob", c.blob), input("onelake", c.onelake), fields(c.scope));
    assert.equal(result.status, c.admitted ? 0 : 1, `${c.case}: ${result.stderr}`);
    if (!c.admitted) assert.equal(result.stdout, "", c.case);
  }
  console.log(`[OK] Recovery inventory: ${cases.length} Lean collection cases.`);
});
