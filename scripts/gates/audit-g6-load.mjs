import { pathToFileURL } from "node:url";
import { readBounded } from "./read-regular-file.mjs";
import { deriveLoadSource, maxLoadSourceBytes, minBatchSamples, readLoadText,
  requireSuccessfulLoadSamples } from "./verify-load-source.mjs";

const engineCount = 5;
const actorsPerEngine = 100;
const actorCount = engineCount * actorsPerEngine;
export const maxActorFixtureBytes = 40 * 1024;
const uuid = "[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}";
const actorRow = new RegExp(`^(\\d{3}),(${uuid}),(${uuid})$`);
const actorMarker = "STAFFMATCH_ACTOR_";
const readyPattern = new RegExp(
  `^STAFFMATCH_ACTOR_READY actor=(\\d{3}) at_ms=(\\d+) evaluate_start_ms=(\\d+) evaluate_elapsed_ms=(\\d+) snapshot_id=(${uuid}) recorded_us=(\\d+)\\r?$`);
const endPattern = /^STAFFMATCH_ACTOR_END actor=(\d{3}) at_ms=(\d+)\r?$/;

function check(ok, reason) {
  if (!ok) throw new Error(`G6 workload audit: ${reason}`);
}

export function parseActorFixture(text) {
  const rows = text.replace(/\r?\n$/, "").split(/\r?\n/);
  check(rows.length === actorCount, `expected exactly ${actorCount} actor rows without a header`);
  const snapshots = new Set();
  return rows.map((row, index) => {
    const match = actorRow.exec(row);
    check(match && Number(match[1]) === index, `actor row ${index + 1}: expected ordered actor ID, job UUID and snapshot UUID`);
    check(!snapshots.has(match[3]), `actor row ${index + 1}: reused evaluation snapshot`);
    snapshots.add(match[3]);
    return { actor: match[1], job_id: match[2], snapshot_id: match[3] };
  });
}

export function auditActorFixture(text) {
  const actors = parseActorFixture(text);
  return { operators: actors.length, evaluation_snapshots: actors.length };
}

function time(value, location) {
  const n = Number(value);
  check(Number.isSafeInteger(n) && n >= 0 && String(n) === value, `${location}: invalid marker time`);
  return n;
}

function readActorMarkers(log, location, seen) {
  const windows = new Map();
  const evaluations = new Map();
  for (let offset = 0, at; (at = log.indexOf(actorMarker, offset)) !== -1;) {
    const newline = log.indexOf("\n", at);
    const end = newline < 0 ? log.length : newline;
    const text = log.slice(at, end);
    const ready = readyPattern.exec(text);
    const match = ready ?? endPattern.exec(text);
    check(match && (at === 0 || /[ \t\n]/.test(log[at - 1])), `${location}: malformed actor marker`);
    const actor = Number(match[1]);
    const ms = time(match[2], location);
    check(actor < actorCount && ms > 0, `${location}: invalid actor or timestamp`);
    if (ready) {
      check(!seen.has(actor) && windows.size < actorsPerEngine, `${location}: duplicate or excess actor`);
      const start = time(ready[3], location);
      const elapsed = time(ready[4], location);
      check(start > 0 && Number.isSafeInteger(start + elapsed) && start + elapsed <= ms,
        `${location}: ready marker precedes the evaluation completion`);
      const recordedUs = time(ready[6], location);
      check(recordedUs > 0, `${location}: invalid recorded_us in verdict receipt`);
      const key = `${start}:${elapsed}`;
      evaluations.set(key, (evaluations.get(key) ?? 0) + 1);
      windows.set(actor, { start: ms, end: null,
        receipt: { actor: ready[1], snapshot_id: ready[5], recorded_us: recordedUs } });
      seen.add(actor);
    } else {
      const window = windows.get(actor);
      check(window && window.end === null && window.start < ms, `${location}: invalid actor end`);
      window.end = ms;
    }
    offset = end + 1;
  }
  check(windows.size === actorsPerEngine && [...windows.values()].every((window) => window.end !== null),
    `${location}: expected ${actorsPerEngine} complete actor intervals`);
  return { windows, evaluations };
}

export function observeLoadWindow(bytes) {
  const seen = new Set();
  const engines = [];
  let batchStart = Infinity;
  let batchEnd = 0;
  let batches = 0;
  const result = deriveLoadSource(bytes, (log, index) => {
    check(index <= engineCount, `expected exactly ${engineCount} engines`);
    const location = `engine ${index}`;
    const engine = readActorMarkers(log, location, seen);
    engines.push(engine);
    return (label, success, start, elapsed) => {
      if (label === "staffmatch-evaluate") {
        const key = `${start}:${elapsed}`;
        const count = engine.evaluations.get(key);
        check(success && count > 0, `${location}: evaluation does not match a ready marker`);
        if (count === 1) engine.evaluations.delete(key);
        else engine.evaluations.set(key, count - 1);
      } else if (label === "staffmatch-batch") {
        check(engine.windows.has(0) && start >= batchEnd, `${location}: batch is on the wrong engine or is not sequential`);
        batchStart = Math.min(batchStart, start);
        batchEnd = start + elapsed;
        batches++;
      }
    };
  });
  requireSuccessfulLoadSamples(result);
  check(engines.length === engineCount, `expected exactly ${engineCount} engines`);
  check(engines.every((engine) => engine.evaluations.size === 0), "ready marker has no matching evaluation");
  check(batches === minBatchSamples, `expected exactly ${minBatchSamples} batch attempts`);
  const intervals = engines.flatMap((engine) => [...engine.windows.values()]);
  const windowStart = Math.max(...intervals.map((window) => window.start));
  const windowEnd = Math.min(...intervals.map((window) => window.end));
  check(windowStart <= batchStart && batchEnd <= windowEnd, "batch attempts must lie inside the common actor window");
  const summary = { source_run: result.source_run, engines: engines.length, operators: seen.size,
    window_start_ms: windowStart, window_end_ms: windowEnd, batch_start_ms: batchStart, batch_end_ms: batchEnd,
    batch_attempts: batches };
  const receipts = intervals.map((window) => window.receipt).sort((a, b) => Number(a.actor) - Number(b.actor));
  return { summary, receipts };
}

export function auditLoadWindow(bytes) {
  return observeLoadWindow(bytes).summary;
}

if (import.meta.main ?? (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href)) {
  try {
    const [mode, file, ...extra] = process.argv.slice(2);
    check(file && !extra.length && (mode === "actors" || mode === "window"),
      "usage: node scripts/gates/audit-g6-load.mjs actors ACTORS_CSV | window LOAD_EVIDENCE");
    const result = mode === "actors" ?
      auditActorFixture(readLoadText(readBounded(file, maxActorFixtureBytes, "actor fixture"), "actor fixture")) :
      auditLoadWindow(readBounded(file, maxLoadSourceBytes, "load source"));
    process.stdout.write(`${JSON.stringify(result)}\n`);
  } catch (error) {
    console.error(`[FAIL] ${error.message}`);
    process.exitCode = 1;
  }
}
