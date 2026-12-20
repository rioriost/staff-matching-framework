import { causalCaseIds, causalReference } from "./causal-retention-fixture.mjs";

export const maxFabricCausalRunBytes = 64 * 1024;
const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
const sha = /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/;
const id = /^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$/;
const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

function requireCheck(condition, message) {
  if (!condition) throw new Error(`G5-3 Fabric causal: ${message}`);
}

function fields(value, names, label) {
  requireCheck(value && typeof value === "object" && !Array.isArray(value) &&
    Object.keys(value).length === names.length && names.every((name) => Object.hasOwn(value, name)),
  `${label} has missing or unexpected fields`);
}

const matches = (value, pattern) => typeof value === "string" && pattern.test(value);
const time = (value) => Number.isSafeInteger(value) && value >= 0;

export function verifyFabricCausalRun(bytes, scope) {
  requireCheck(bytes.length > 0 && bytes.length <= maxFabricCausalRunBytes, "receipt size is invalid");
  let json, run;
  try {
    json = decoder.decode(bytes);
    run = JSON.parse(json);
  } catch (error) {
    if (!(error instanceof TypeError || error instanceof SyntaxError)) throw error;
    throw new Error("G5-3 Fabric causal: invalid UTF-8 JSON");
  }
  requireCheck(JSON.stringify(run) === (json.endsWith("\n") ? json.slice(0, -1) : json),
    "expected compact JSON without duplicate keys");
  const locations = ["workspaceId", "lakehouseId", "semanticModelId", "dataAgentId"];
  const subject = ["candidateRevision", ...locations];
  fields(run, ["schemaVersion", ...subject, "cases"], "causal run");
  requireCheck(run.schemaVersion === 1 && matches(run.candidateRevision, sha) &&
    locations.every((name) => matches(run[name], uuid)), "invalid version or candidate or Fabric identifiers");
  requireCheck(subject.every((name) => run[name] === scope[name]), "candidate or Fabric location differs from the cohort run");
  const { startMs, endMs } = scope;
  requireCheck(time(startMs) && time(endMs) && startMs <= endMs, "invalid observation window");

  const remaining = new Set(causalCaseIds);
  const requests = new Set();
  requireCheck(Array.isArray(run.cases) && run.cases.length === remaining.size, "missing or extra cases");
  for (const entry of run.cases) {
    fields(entry, ["caseId", "fixtureSha256", "requestId", "observedAtMs", "effects", "topFactors"], "case");
    requireCheck(remaining.delete(entry.caseId), "unknown or duplicate case");
    const label = entry.caseId;
    requireCheck(matches(entry.requestId, id) && !requests.has(entry.requestId), `${label} lacks a distinct request ID`);
    requests.add(entry.requestId);
    requireCheck(time(entry.observedAtMs) && startMs <= entry.observedAtMs && entry.observedAtMs <= endMs,
      `${label} is outside the observation window`);
    const reference = causalReference(label);
    requireCheck(entry.fixtureSha256 === reference.fixtureSha256, `${label} does not bind the reference fixture bytes`);
    const effects = new Map(reference.effects.map((effect) => [effect.factor, effect]));
    requireCheck(Array.isArray(entry.effects) && entry.effects.length === effects.size, `${label} lacks all three factors`);
    for (const effect of entry.effects) {
      fields(effect, ["factor", "effectBp", "significant"], `${label} effect`);
      const expected = effects.get(effect.factor);
      requireCheck(expected && effects.delete(effect.factor) && expected.effectBp === effect.effectBp &&
        expected.significant === effect.significant, `${label} effect or significance differs from the reference`);
    }
    requireCheck(Array.isArray(entry.topFactors) && entry.topFactors.length === reference.topFactors.length &&
      reference.topFactors.every((factor, index) => factor === entry.topFactors[index]),
    `${label} ranking differs from the reference`);
  }
  return requests.size;
}
