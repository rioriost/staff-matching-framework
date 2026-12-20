import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { syntheticHorizonDbSource, validMetrics } from "./g6-evidence-metrics-fixture.mjs";
import { maxHorizonDbSourceBytes, verifyHorizonDbSource } from "./verify-horizondb-source.mjs";

const scope = "/subscriptions/01234567-89ab-cdef-0123-456789abcdef/resourceGroups";
const cluster = `${scope}/g6-database/providers/Microsoft.HorizonDb/clusters/g6-cluster`;
const connection = `${cluster}/privateEndpointConnections/g6-connection`;
const endpoint = `${scope}/g6-network/providers/Microsoft.Network/privateEndpoints/g6-endpoint`;
const automatic = "privateLinkServiceConnections";
const manual = "manualPrivateLinkServiceConnections";
const encode = (source, suffix = "") => Buffer.from(JSON.stringify(source) + suffix);

// Synthetic IDs and ARM response bodies; no live infrastructure or operation is attested here.
function fixture(listKey = automatic) {
  const link = {
    name: "g6-link",
    properties: {
      privateLinkServiceId: cluster,
      groupIds: ["g6-cluster"],
      privateLinkServiceConnectionState: { status: "Approved" },
    },
  };
  return {
    source: {
      cluster: {
        id: cluster, type: "Microsoft.HorizonDb/clusters", location: "japaneast",
        properties: { network: { publicAccess: "Disabled" }, provisioningState: "Succeeded" },
      },
      private_endpoint_connection: {
        id: connection, type: "Microsoft.HorizonDb/clusters/privateEndpointConnections",
        properties: {
          privateEndpoint: { id: endpoint },
          privateLinkServiceConnectionState: { status: "Approved", description: "Approved by the resource owner" },
        },
      },
      private_endpoint: {
        id: endpoint, type: "Microsoft.Network/privateEndpoints", location: "japaneast",
        properties: { provisioningState: "Succeeded", [listKey]: [link] },
      },
      operations: "Reviewer’s functional, DNS and TLS observations.\nSynthetic test evidence.",
    },
    report: {
      resources: { cluster, private_endpoint_connection: connection, private_endpoint: endpoint.toUpperCase() },
      network: {
        public_access: "Disabled",
        connection_status: "Approved",
        endpoint_state: "Succeeded",
        connection_endpoint_id: endpoint.toLowerCase(),
        endpoint_service_id: cluster.toUpperCase(),
        endpoint_group_ids: ["g6-cluster"],
      },
    },
    link,
  };
}

function rejects(edit, field) {
  const sample = fixture();
  edit(sample);
  assert.throws(() => verifyHorizonDbSource(encode(sample.source), sample.report), {
    name: "Error",
    message: new RegExp(`^G6 HorizonDB source: .*${field.source}`),
  });
}

test("matches automatic ARM connection evidence with an empty manual list", () => {
  const { source, report } = fixture();
  source.private_endpoint.properties[manual] = [];
  assert.doesNotThrow(() => verifyHorizonDbSource(encode(source), report));
});

test("matches manual ARM connection evidence with an absent automatic list and a final LF", () => {
  const { source, report } = fixture(manual);
  assert.doesNotThrow(() => verifyHorizonDbSource(encode(source, "\n"), report));
});

test("rejects substituted top-level ARM resources and untyped or padded IDs", () => {
  for (const key of ["cluster", "private_endpoint_connection", "private_endpoint"]) {
    rejects(({ source }) => { source[key].id += "-other"; }, new RegExp(`${key}\\.id`));
  }
  rejects(({ source }) => { source.cluster.id = [cluster]; }, /cluster\.id/);
  rejects(({ source }) => { source.cluster.id = ` ${cluster}`; }, /cluster\.id/);
});

test("rejects differences in public access, approval, and endpoint provisioning state", () => {
  rejects(({ source }) => { source.cluster.properties.network.publicAccess = "Enabled"; }, /publicAccess/);
  rejects(({ source }) => {
    source.private_endpoint_connection.properties.privateLinkServiceConnectionState.status = "Pending";
  }, /status/);
  rejects(({ source }) => { source.private_endpoint.properties.provisioningState = "Failed"; }, /provisioningState/);
});

test("rejects mismatched endpoint links, cross-cluster service links, and nonexact groups", () => {
  rejects(({ source }) => {
    source.private_endpoint_connection.properties.privateEndpoint.id += "-other";
  }, /privateEndpoint\.id/);
  rejects(({ link }) => { link.properties.privateLinkServiceId += "-other"; }, /privateLinkServiceId/);
  for (const groupIds of ["g6-cluster", ["G6-CLUSTER"], ["g6-cluster", "another-group"]]) {
    rejects(({ link }) => { link.properties.groupIds = groupIds; }, /groupIds/);
  }
});

test("requires exactly one total connection and rejects malformed list fields", () => {
  rejects(({ source }) => { delete source.private_endpoint.properties[automatic]; }, /exactly one/);
  rejects(({ source, link }) => { source.private_endpoint.properties[automatic].push(link); }, /exactly one/);
  rejects(({ source, link }) => { source.private_endpoint.properties[manual] = [link]; }, /exactly one/);
  rejects(({ source }) => { source.private_endpoint.properties[manual] = null; }, /must be an array/);
  rejects(({ source }) => { source.private_endpoint.properties[automatic] = {}; }, /must be an array/);
  rejects(({ source }) => { source.private_endpoint.properties[automatic] = [null]; }, /privateLinkServiceId/);
});

test("requires an exact envelope of ARM objects and nonempty operations text", () => {
  rejects(({ source }) => { source.extra = {}; }, /expected exactly/);
  rejects(({ source }) => { delete source.operations; }, /expected exactly/);
  rejects(({ source }) => { source.private_endpoint_connection = null; }, /must be an ARM object/);
  for (const operations of [null, "", " \n\t"]) {
    rejects(({ source }) => { source.operations = operations; }, /operations must be nonempty text/);
  }
});

test("rejects malformed UTF-8 or JSON and noncompact or duplicate-key input", () => {
  const { source, report } = fixture();
  const text = JSON.stringify(source);
  const noncompact = /^G6 HorizonDB source: expected compact JSON/;
  const invalid = /^G6 HorizonDB source: invalid UTF-8 JSON/;
  for (const bytes of [
    Buffer.from([0xff, 0x22]),
    Buffer.from("\ufeff" + text),
    Buffer.from(text.slice(0, -1)),
  ]) {
    assert.throws(() => verifyHorizonDbSource(bytes, report), { name: "Error", message: invalid });
  }
  for (const bytes of [
    Buffer.from(JSON.stringify(source, null, 2)),
    Buffer.from(text.replace('"publicAccess":"Disabled"', '"publicAccess":"Disabled","publicAccess":"Disabled"')),
    encode(source, "\n\n"),
  ]) {
    assert.throws(() => verifyHorizonDbSource(bytes, report), { name: "Error", message: noncompact });
  }
});

function sourcePreparation(t) {
  const directory = mkdtempSync(join(tmpdir(), "staffmatch-horizondb-source-"));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const names = ["observations.json", "cluster.json", "connection.json", "endpoint.json", "operations.txt"];
  const metrics = validMetrics("1".repeat(40));
  delete metrics.horizondb.source_sha256;
  const source = syntheticHorizonDbSource(metrics.horizondb);
  source.operations = "Synthetic:\tTLS note with \"quoted  text\".\r\nDNS checked.\n";
  source.cluster.tags = { fixture: "release  fixture", quoted: "field with \\ and \"" };
  const pretty = (value) => `${JSON.stringify(value, null, 2)}\n`;
  const write = (name, value) => writeFileSync(join(directory, name), value);
  const args = names.map((name) => join(directory, name));
  write(names[0], pretty({ metrics }));
  write(names[1], pretty(source.cluster));
  write(names[2], pretty(source.private_endpoint_connection));
  write(names[3], pretty(source.private_endpoint));
  write(names[4], source.operations);
  const destination = join(directory, "horizondb.evidence");
  const prepare = () => {
    const result = spawnSync(process.execPath, ["scripts/gates/prepare-horizondb-source.mjs", ...args, directory], {
      encoding: "utf8", timeout: 10_000,
    });
    assert.ifError(result.error);
    return result;
  };
  return { destination, metrics, source, prepare, pretty, write };
}

test("prepares one compact source from the saved ARM objects without replacing an existing original", (t) => {
  const { destination, source, metrics, prepare } = sourcePreparation(t);
  const result = prepare();
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stderr, /^\[UNSIGNED\].*release admission were not verified\./);
  assert.equal(result.stdout, "");
  const bytes = readFileSync(destination);
  assert.deepEqual(bytes, encode(source));
  assert.equal(statSync(destination).mode & 0o077, 0);
  verifyHorizonDbSource(bytes, metrics.horizondb);
  const repeated = prepare();
  assert.equal(repeated.status, 1);
  assert.match(repeated.stderr, /EEXIST/);
  assert.deepEqual(readFileSync(destination), bytes);
});

test("publishes no source when ARM responses disagree or the originals are ambiguous", (t) => {
  const { destination, source, metrics, prepare, pretty, write } = sourcePreparation(t);
  const reject = (message) => {
    const result = prepare();
    assert.equal(result.status, 1);
    assert.match(result.stderr, message);
    assert.equal(existsSync(destination), false);
  };
  const original = pretty(source.cluster);
  write("cluster.json", original.replace('"Disabled"', '"Enabled"'));
  reject(/must match the signed public access setting/);
  write("cluster.json", original.replace('"publicAccess":', '"publicAccess":"Enabled", "publicAccess":'));
  reject(/compact serialization after removing insignificant whitespace/);
  write("cluster.json", original);
  write("operations.txt", Buffer.from([0xff, 0x22]));
  reject(/operations notes: invalid UTF-8/);
  write("operations.txt", source.operations);
  metrics.horizondb.network.public_access = "Enabled";
  write("observations.json", pretty({ metrics }));
  reject(/metrics\.horizondb\.network\.public_access: expected "Disabled"/);
});

test("handles large ARM strings and enforces the combined evidence byte limit", (t) => {
  const { destination, source, prepare, pretty, write } = sourcePreparation(t);
  source.cluster.tags.fixture = "";
  const room = maxHorizonDbSourceBytes - encode(source).length;
  source.cluster.tags.fixture = "x".repeat(room + 1);
  write("cluster.json", pretty(source.cluster));
  const tooLarge = prepare();
  assert.equal(tooLarge.status, 1);
  assert.match(tooLarge.stderr, /source exceeds the G6 size limit/);
  assert.equal(existsSync(destination), false);

  source.cluster.tags.fixture = source.cluster.tags.fixture.slice(1);
  write("cluster.json", pretty(source.cluster));
  const full = prepare();
  assert.equal(full.status, 0, full.stderr);
  assert.equal(statSync(destination).size, maxHorizonDbSourceBytes);
});
