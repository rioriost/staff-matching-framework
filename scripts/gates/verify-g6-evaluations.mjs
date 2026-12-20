import { createHash } from "node:crypto";
import { pathToFileURL } from "node:url";
import { maxActorFixtureBytes, observeLoadWindow, parseActorFixture } from "./audit-g6-load.mjs";
import { readBounded } from "./read-regular-file.mjs";
import { maxLoadSourceBytes, readLoadText } from "./verify-load-source.mjs";

export const maxEvaluationObservationBytes = 512 * 1024;
const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
const sha256 = /^[0-9a-f]{64}$/;
const revision = /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/;
const hash = (bytes) => createHash("sha256").update(bytes).digest("hex");
const matches = (value, pattern) => typeof value === "string" && pattern.test(value);
const positiveTime = (n) => Number.isSafeInteger(n) && n > 0;

function check(ok, reason) {
  if (!ok) throw new Error(`G6 evaluation evidence: ${reason}`);
}

function hasKeys(value, keys) {
  return value !== null && typeof value === "object" && !Array.isArray(value) &&
    Object.keys(value).length === keys.length && keys.every((key) => Object.hasOwn(value, key));
}

function readObservation(bytes, name, commit, actorsHash, fixture) {
  check(bytes.length <= maxEvaluationObservationBytes, `${name}: observation is too large`);
  const text = readLoadText(bytes, `${name} evaluation observation`).replace(/\n$/, "");
  let observation;
  try {
    observation = JSON.parse(text);
  } catch {
    throw new Error(`G6 evaluation evidence: ${name}: invalid observation JSON`);
  }
  check(text === JSON.stringify(observation), `${name}: expected compact JSON without duplicate keys`);
  check(hasKeys(observation, ["schema", "candidate_commit", "fixture_run", "tenant_id", "actors_sha256",
    "db_target_sha256", "observed_us", "placement", "actors"]) && observation.schema === 1 &&
    observation.candidate_commit === commit && observation.actors_sha256 === actorsHash &&
    matches(observation.fixture_run, uuid) && matches(observation.tenant_id, uuid) &&
    matches(observation.db_target_sha256, sha256) && positiveTime(observation.observed_us),
    `${name}: observation does not identify this candidate and fixture`);
  const { placement, actors } = observation;
  check(hasKeys(placement, ["generation", "mode"]) &&
    matches(placement.generation, /^[1-9]\d{0,18}$/) && BigInt(placement.generation) <= 9_223_372_036_854_775_807n &&
    ["shared_rls", "deployment_stamp"].includes(placement.mode), `${name}: invalid tenant placement`);
  check(Array.isArray(actors) && actors.length === fixture.length, `${name}: expected a complete actor observation`);
  const owners = new Set();
  for (const [index, row] of actors.entries()) {
    const expected = fixture[index];
    check(hasKeys(row, ["actor", "job_id", "snapshot_id", "operator_id", "snapshot_sha256", "evaluation"]) &&
      row.actor === expected.actor && row.job_id === expected.job_id && row.snapshot_id === expected.snapshot_id &&
      matches(row.operator_id, uuid) && matches(row.snapshot_sha256, sha256),
    `${name}: scope or snapshot mismatch for actor ${expected.actor}`);
    check(!owners.has(row.operator_id), `${name}: duplicate snapshot owner`);
    owners.add(row.operator_id);
  }
  return observation;
}

export function verifyFreshLoadEvaluations(commit, actorBytes, loadBytes, beforeBytes, afterBytes) {
  check(matches(commit, revision), "expected a full lowercase candidate SHA");
  check(actorBytes.length <= maxActorFixtureBytes, "actor fixture is too large");
  const fixture = parseActorFixture(readLoadText(actorBytes, "actor fixture"));
  const actorsHash = hash(actorBytes);
  const before = readObservation(beforeBytes, "before", commit, actorsHash, fixture);
  const after = readObservation(afterBytes, "after", commit, actorsHash, fixture);
  check(before.fixture_run === after.fixture_run && before.tenant_id === after.tenant_id &&
    before.db_target_sha256 === after.db_target_sha256 && before.placement.generation === after.placement.generation &&
    before.placement.mode === after.placement.mode, "before and after target different runs, tenants, or placements");
  check(before.observed_us < after.observed_us, "observations are not in chronological order");
  const { summary, receipts } = observeLoadWindow(loadBytes);
  check(receipts.length === fixture.length, "expected exactly one workload receipt per actor");
  for (const [index, prior] of before.actors.entries()) {
    const current = after.actors[index];
    const receipt = receipts[index];
    const { evaluation } = current;
    const actor = prior.actor;
    check(prior.operator_id === current.operator_id && prior.snapshot_sha256 === current.snapshot_sha256,
      `snapshot identity or content changed for actor ${actor}`);
    check(prior.evaluation === null, `evaluation already existed before the run for actor ${actor}`);
    check(hasKeys(evaluation, ["verdict", "reason_code", "recorded_us"]) &&
      evaluation.verdict === "ACCEPT" && evaluation.reason_code === "VERIFIED_REQUIREMENTS" &&
      positiveTime(evaluation.recorded_us), `missing or unexpected stored verdict for actor ${actor}`);
    check(receipt.actor === actor && receipt.snapshot_id === current.snapshot_id &&
      receipt.recorded_us === evaluation.recorded_us, `workload receipt differs from stored verdict for actor ${actor}`);
    check(before.observed_us < evaluation.recorded_us && evaluation.recorded_us <= after.observed_us,
      `verdict falls outside the database observation interval for actor ${actor}`);
  }
  return { candidate_commit: commit, fixture_run: before.fixture_run, source_run: summary.source_run,
    new_evaluations: receipts.length, before_us: before.observed_us, after_us: after.observed_us,
    input_sha256: { actors: actorsHash, load: hash(loadBytes), before: hash(beforeBytes), after: hash(afterBytes) } };
}

if (import.meta.main ?? (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href)) {
  try {
    const [commit, actors, load, before, after, ...extra] = process.argv.slice(2);
    check(commit && actors && load && before && after && extra.length === 0,
      "usage: node scripts/gates/verify-g6-evaluations.mjs FULL_SHA ACTORS_CSV LOAD_EVIDENCE BEFORE_JSON AFTER_JSON");
    const result = verifyFreshLoadEvaluations(commit,
      readBounded(actors, maxActorFixtureBytes, "actor fixture"),
      readBounded(load, maxLoadSourceBytes, "load source"),
      readBounded(before, maxEvaluationObservationBytes, "before evaluation observation"),
      readBounded(after, maxEvaluationObservationBytes, "after evaluation observation"));
    process.stdout.write(`${JSON.stringify(result)}\n`);
    console.error("[UNSIGNED] Verified evaluation observations only, not deployment provenance or G6 admission.");
  } catch (error) {
    console.error(`[FAIL] ${error.message}`);
    process.exitCode = 1;
  }
}
