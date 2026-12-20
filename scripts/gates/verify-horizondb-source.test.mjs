import assert from "node:assert/strict";
import test from "node:test";
import { verifyHorizonDbSource } from "./verify-horizondb-source.mjs";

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
