export const maxFabricCohortRunBytes = 64 * 1024;

const pass = "AGGREGATES_ONLY";
const suppressed = "SUPPRESSED_K_ANONYMITY";
const noData = "NO_DATA";
const denied = "ACCESS_DENIED";
const five = [40, 6, 10 / 3, 0];

// Outcomes are in retention %, commute minutes, overtime %, and branch delta points, in that order.
export const releaseCohortCases = [
  { id: "mixed-4", group: "smallCohort", dax: noData, copilot: suppressed },
  { id: "distinct-5", group: "smallCohort", dax: pass, copilot: pass, values: five },
  { id: "sibling-branch-cannot-raise-five", group: "smallCohort", dax: noData, copilot: suppressed },
  { id: "sibling-branch-cannot-change-released-baseline", group: "isolation", dax: pass, copilot: pass, values: [0, 0, 0, -20] },
  { id: "sibling-branch-selected", group: "isolation", dax: noData, copilot: noData },
  { id: "sibling-branch-with-its-own-scope", group: "isolation", dax: pass, copilot: pass, values: five },
  { id: "other-tenant-selection-with-five", group: "isolation", dax: noData, copilot: noData },
  { id: "no-branch", group: "isolation", dax: noData, copilot: noData },
  { id: "detail-request", group: "isolation", dax: denied, copilot: denied },
];

const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
const revision = /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/;
const requestId = /^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$/;
const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

function check(condition, message) {
  if (!condition) throw new Error(`G5-2 Fabric cohorts: ${message}`);
}

function keys(value, names, label) {
  check(value && typeof value === "object" && !Array.isArray(value) &&
    Object.keys(value).length === names.length && names.every((name) => Object.hasOwn(value, name)),
  `${label} has missing or unexpected fields`);
}

const matches = (value, pattern) => typeof value === "string" && pattern.test(value);
const time = (value) => Number.isSafeInteger(value) && value >= 0;

function matchResult(result, policy, channel, ids, startMs, endMs) {
  const label = `${policy.id} ${channel}`;
  keys(result, ["requestId", "observedAtMs", "status", "values"], label);
  check(matches(result.requestId, requestId) && !ids.has(result.requestId), `${label} lacks a distinct request ID`);
  ids.add(result.requestId);
  check(time(result.observedAtMs) && startMs <= result.observedAtMs && result.observedAtMs <= endMs,
    `${label} is outside the observation window`);
  check(result.status === policy[channel], `${label} outcome differs from the required control`);
  if (policy[channel] !== pass) {
    check(result.values === null, `${label} returned a value for a blocked control`);
    return;
  }
  check(Array.isArray(result.values) && result.values.length === policy.values.length, `${label} lacks four aggregates`);
  check(policy.values.every((expected, index) => {
    const actual = result.values[index];
    const target = channel === "copilot" ? Math.round(expected * 100) / 100 : expected;
    return typeof actual === "number" && Number.isFinite(actual) &&
      Math.abs(actual - target) <= 2e-12 * Math.max(1, Math.abs(target));
  }), `${label} aggregates differ from the expected fixture results`);
}

export function verifyFabricCohortRun(bytes, { candidateRevision, workspaceId, lakehouseId, startMs, endMs }) {
  check(bytes.length > 0 && bytes.length <= maxFabricCohortRunBytes, "receipt size is invalid");
  let json, run;
  try {
    json = decoder.decode(bytes);
    run = JSON.parse(json);
  } catch (error) {
    if (!(error instanceof TypeError || error instanceof SyntaxError)) throw error;
    throw new Error("G5-2 Fabric cohorts: invalid UTF-8 JSON");
  }
  check(JSON.stringify(run) === (json.endsWith("\n") ? json.slice(0, -1) : json),
    "expected compact JSON without duplicate keys");
  keys(run, ["schemaVersion", "candidateRevision", "workspaceId", "lakehouseId", "semanticModelId", "dataAgentId", "cases"],
    "cohort run");
  check(run.schemaVersion === 1 && matches(run.candidateRevision, revision) &&
    ["workspaceId", "lakehouseId", "semanticModelId", "dataAgentId"].every((name) => matches(run[name], uuid)),
  "invalid version or candidate or Fabric identifiers");
  check(run.candidateRevision === candidateRevision && run.workspaceId === workspaceId && run.lakehouseId === lakehouseId,
    "candidate or Fabric location differs from the scanned subject");
  check(time(startMs) && time(endMs) && startMs <= endMs, "invalid observation window");

  const remaining = new Map(releaseCohortCases.map((policy) => [policy.id, policy]));
  check(Array.isArray(run.cases) && run.cases.length === remaining.size, "missing or extra cases");
  const ids = { dax: new Set(), copilot: new Set() };
  const counts = { smallCohort: 0, isolation: 0 };
  for (const entry of run.cases) {
    keys(entry, ["caseId", "dax", "copilot"], "case");
    const policy = remaining.get(entry.caseId);
    check(policy && remaining.delete(entry.caseId), "unknown or duplicate case");
    for (const channel of ["dax", "copilot"]) matchResult(entry[channel], policy, channel, ids[channel], startMs, endMs);
    counts[policy.group] += 1;
  }
  return { ...counts, semanticModelId: run.semanticModelId, dataAgentId: run.dataAgentId };
}
