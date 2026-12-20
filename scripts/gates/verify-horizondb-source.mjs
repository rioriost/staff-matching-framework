const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });
const resourceKeys = ["cluster", "private_endpoint_connection", "private_endpoint"];

export const maxHorizonDbSourceBytes = 16 * 1024 ** 2;

function check(condition, message) {
  if (!condition) throw new Error(`G6 HorizonDB source: ${message}`);
}

function isRecord(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function parseSource(bytes) {
  let text, source, compact;
  try {
    text = decoder.decode(bytes);
    source = JSON.parse(text);
    compact = JSON.stringify(source);
  } catch {
    throw new Error("G6 HorizonDB source: invalid UTF-8 JSON");
  }
  check(text === compact || text === `${compact}\n`, "expected compact JSON without duplicate keys or trailing bytes");
  return source;
}

function matchId(actual, expected, path) {
  check(typeof actual === "string" && actual.toLowerCase() === expected.toLowerCase(),
    `${path} must match the signed ARM ID`);
}

function connectionList(properties, key) {
  if (!Object.hasOwn(properties, key)) return [];
  const list = properties[key];
  check(Array.isArray(list), `private_endpoint.properties.${key} must be an array`);
  return list;
}

export function verifyHorizonDbSource(bytes, { resources, network }) {
  const source = parseSource(bytes);
  check(isRecord(source) && Object.keys(source).length === resourceKeys.length + 1 &&
    Object.hasOwn(source, "operations") && resourceKeys.every((key) => Object.hasOwn(source, key)),
    "expected exactly cluster, private_endpoint_connection, private_endpoint, and operations");
  // The signed reviewer, not this verifier, attests to the functional, DNS and TLS results.
  check(typeof source.operations === "string" && source.operations.trim().length > 0, "operations must be nonempty text");
  for (const key of resourceKeys) {
    check(isRecord(source[key]), `${key} must be an ARM object`);
    matchId(source[key].id, resources[key], `${key}.id`);
  }

  const { cluster, private_endpoint_connection: connection, private_endpoint: endpoint } = source;
  check(cluster.properties?.network?.publicAccess === network.public_access,
    "cluster.properties.network.publicAccess must match the signed public access setting");
  matchId(connection.properties?.privateEndpoint?.id, network.connection_endpoint_id,
    "private_endpoint_connection.properties.privateEndpoint.id");
  check(connection.properties?.privateLinkServiceConnectionState?.status === network.connection_status,
    "private_endpoint_connection.properties.privateLinkServiceConnectionState.status must match the signed connection status");
  check(isRecord(endpoint.properties), "private_endpoint.properties must be an object");
  check(endpoint.properties.provisioningState === network.endpoint_state,
    "private_endpoint.properties.provisioningState must match the signed endpoint state");

  const automatic = connectionList(endpoint.properties, "privateLinkServiceConnections");
  const manual = connectionList(endpoint.properties, "manualPrivateLinkServiceConnections");
  check(automatic.length + manual.length === 1, "private_endpoint must have exactly one private link service connection");
  const link = (automatic.length ? automatic[0] : manual[0])?.properties;
  matchId(link?.privateLinkServiceId, network.endpoint_service_id, "private link service connection properties.privateLinkServiceId");
  const groupIds = link.groupIds;
  check(Array.isArray(groupIds) && groupIds.length === network.endpoint_group_ids.length &&
    groupIds.every((id, index) => id === network.endpoint_group_ids[index]),
    "private link service connection properties.groupIds must match the signed group IDs");
}
