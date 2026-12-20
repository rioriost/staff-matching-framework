import { createHash } from "node:crypto";

export const maxLoadSourceBytes = 64 * 1024 ** 2;
export const minSearchSamples = 500;
export const minBatchSamples = 30;
const decode = (bytes) => new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes);
const runPattern = /^[A-Za-z0-9][A-Za-z0-9_.:/-]{0,199}$/;
const enginePattern = /^[A-Za-z0-9][A-Za-z0-9_.-]{0,119}\.csv$/;
const labels = ["staffmatch-search", "staffmatch-evaluate", "staffmatch-batch"];
const batchMarker = "STAFFMATCH_BATCH_OK";
const batchMarkPattern = /^STAFFMATCH_BATCH_OK start_ms=(\d+) elapsed_ms=(\d+) candidate_staff=(\d+)\r?$/;

function check(ok, reason) {
  if (!ok) throw new Error(`G6 load source: ${reason}`);
}

function hasKeys(object, keys) {
  return object && typeof object === "object" && !Array.isArray(object) &&
    Object.keys(object).length === keys.length && keys.every((key) => Object.hasOwn(object, key));
}

function* records(text, location) {
  let i = text.charCodeAt(0) === 0xfeff ? 1 : 0;
  let row = [];
  while (i < text.length) {
    const start = i;
    if (text[i] === '"') {
      i++;
      let quote = text.indexOf('"', i);
      while (quote >= 0 && text[quote + 1] === '"') quote = text.indexOf('"', quote + 2);
      check(quote >= 0, `${location}: unclosed quoted CSV field`);
      row.push(text.slice(i, quote).replaceAll('""', '"'));
      i = quote + 1;
    } else {
      while (i < text.length && text[i] !== "," && text[i] !== "\r" && text[i] !== "\n") {
        if (text[i] === '"') throw new Error(`G6 load source: ${location}: unexpected quote in CSV field`);
        i++;
      }
      row.push(text.slice(start, i));
    }
    check(row.length <= 128, `${location}: too many CSV columns`);
    if (text[i] === ",") {
      i++;
      if (i === text.length) {
        check(row.length < 128, `${location}: too many CSV columns`);
        row.push("");
      }
    } else {
      if (text[i] === "\r") {
        check(text[i + 1] === "\n", `${location}: expected CRLF`);
        i++;
      }
      check(i === text.length || text[i] === "\n", `${location}: unexpected text after quoted CSV field`);
      yield row;
      row = [];
      i++;
    }
  }
  if (row.length) yield row;
}

function number(value, location, field) {
  const n = Number(value);
  check(Number.isSafeInteger(n) && n >= 0 && String(n) === value, `${location}: invalid ${field}`);
  return n;
}

function collectBatchMarks(log, expected, location, result) {
  check(!log.includes("\0"), `${location}: invalid worker log text`);
  for (let offset = 0, at; (at = log.indexOf(batchMarker, offset)) !== -1;) {
    const nextLine = log.indexOf("\n", at);
    const end = nextLine < 0 ? log.length : nextLine;
    const marker = batchMarkPattern.exec(log.slice(at, end));
    check(marker && (at === 0 || /[ \t\n]/.test(log[at - 1])),
      `${location}: malformed batch marker`);
    const start = number(marker[1], location, "marker start_ms");
    const ms = number(marker[2], location, "marker elapsed_ms");
    const staff = number(marker[3], location, "marker candidate_staff");
    check(staff >= 10_000 && staff <= 25_000, `${location}: batch marker candidate_staff is outside 10000..25000`);
    const key = `${start}:${ms}`;
    const pending = expected.get(key);
    check(pending > 0, `${location}: batch marker has no unmatched successful batch sample`);
    if (pending === 1) expected.delete(key);
    else expected.set(key, pending - 1);
    result.batch_items = Math.min(result.batch_items, staff);
    offset = end + 1;
  }
  check(expected.size === 0, `${location}: missing batch markers for successful batch samples`);
}

function collectEngine(text, workerLog, ordinal, result, observeSample) {
  const location = `engine ${ordinal}`;
  check(typeof text === "string" && !text.includes("\0"), `${location}: invalid CSV text`);
  const rows = records(text, location);
  const header = rows.next().value;
  check(header?.length && !header.includes("") && new Set(header).size === header.length,
    `${location}: missing or duplicate CSV header`);
  check(!header.some((column) => /^(?:samplecount|errorcount)$/i.test(column)),
    `${location}: grouped samples are not individual requests`);
  const [timestamp, elapsed, label, success] = ["timeStamp", "elapsed", "label", "success"].map((name) => header.indexOf(name));
  check([timestamp, elapsed, label, success].every((i) => i >= 0), `${location}: missing JMeter CSV columns`);
  const initialRequests = result.requests;
  const batches = new Map();
  for (const row of rows) {
    const line = `${location}, sample ${result.requests - initialRequests + 1}`;
    check(row.length === header.length, `${line}: CSV field count does not match header`);
    const start = number(row[timestamp], line, "timeStamp");
    const ms = number(row[elapsed], line, "elapsed");
    check(start > 0 && Number.isSafeInteger(start + ms) && Number.isSafeInteger(ms * 1000),
      `${line}: sample time cannot be represented exactly`);
    check(row[success] === "true" || row[success] === "false", `${line}: invalid success flag`);
    check(labels.includes(row[label]), `${line}: unexpected sampler label`);
    result.first_sample_ms = Math.min(result.first_sample_ms, start);
    result.last_sample_end_ms = Math.max(result.last_sample_end_ms, start + ms);
    result.requests++;
    const sampleLabel = row[label];
    const succeeded = row[success] === "true";
    if (!succeeded) result.errors++;
    else result.successful_samples[sampleLabel]++;
    if (sampleLabel === "staffmatch-search") result.search_samples_us.push(ms * 1000);
    if (sampleLabel === "staffmatch-batch") {
      result.batch_samples_us.push(ms * 1000);
      if (succeeded) {
        const key = `${start}:${ms}`;
        batches.set(key, (batches.get(key) ?? 0) + 1);
      }
    }
    observeSample?.(sampleLabel, succeeded, start, ms);
  }
  check(result.requests > initialRequests, `${location}: no samples`);
  collectBatchMarks(workerLog, batches, location, result);
}

export function encodeLoadSource(source_run, engines) {
  const bytes = Buffer.from(JSON.stringify({ source_run, engines }));
  check(bytes.length <= maxLoadSourceBytes, "source exceeds the 64 MiB limit");
  return bytes;
}

export function readLoadText(bytes, label) {
  try {
    return decode(bytes);
  } catch {
    throw new Error(`G6 load source: ${label} is not valid UTF-8`);
  }
}

export function deriveLoadSource(bytes, observeEngine) {
  check(bytes.length <= maxLoadSourceBytes, "source exceeds the 64 MiB limit");
  let text, source;
  try {
    text = decode(bytes);
    source = JSON.parse(text);
  } catch {
    throw new Error("G6 load source: invalid UTF-8 JSON");
  }
  check(text === JSON.stringify(source), "expected compact JSON without duplicate keys or trailing bytes");
  check(hasKeys(source, ["source_run", "engines"]) && typeof source.source_run === "string" &&
    runPattern.test(source.source_run) && source.source_run === source.source_run.trim(),
    "expected a source run reference and engine exports");
  const { source_run, engines } = source;
  check(Array.isArray(engines) && engines.length > 0, "expected at least one engine export");
  const result = { requests: 0, errors: 0, search_samples_us: [], batch_samples_us: [], batch_items: Infinity,
    successful_samples: Object.fromEntries(labels.map((label) => [label, 0])),
    first_sample_ms: Infinity, last_sample_end_ms: 0 };
  const digests = new Set();
  let lastEngine = "";
  for (const [index, engine] of engines.entries()) {
    check(hasKeys(engine, ["name", "csv", "worker_log"]) && typeof engine.name === "string" &&
      enginePattern.test(engine.name) && engine.name > lastEngine && engine.name.endsWith(".csv") &&
      typeof engine.csv === "string" && typeof engine.worker_log === "string",
      "expected unique engine CSV names in ascending byte order, with one worker log per CSV");
    check(engine.csv.isWellFormed(), `engine ${index + 1}: CSV text is not valid Unicode`);
    check(engine.worker_log.isWellFormed(), `engine ${index + 1}: worker log text is not valid Unicode`);
    lastEngine = engine.name;
    const digest = createHash("sha256").update(engine.csv).digest("hex");
    check(!digests.has(digest), "duplicate engine CSV contents");
    digests.add(digest);
    const ordinal = index + 1;
    collectEngine(engine.csv, engine.worker_log, ordinal, result, observeEngine?.(engine.worker_log, ordinal));
  }
  return { source_run, ...result, batch_items: result.batch_items === Infinity ? null : result.batch_items };
}

export function requireSuccessfulLoadSamples({ successful_samples }) {
  for (const [label, min] of [
    ["staffmatch-search", minSearchSamples], ["staffmatch-batch", minBatchSamples], ["staffmatch-evaluate", 1],
  ]) {
    check(successful_samples[label] >= min, `expected at least ${min} successful ${label} samples`);
  }
}

export function verifyLoadSource(bytes, { load, sourceRun, start, end }) {
  const actual = deriveLoadSource(bytes);
  check(actual.source_run === sourceRun, "source run does not match the signed load reference");
  check(start <= actual.first_sample_ms && actual.last_sample_end_ms <= end,
    "samples must be inside the signed observation window");
  for (const key of ["requests", "errors"]) {
    check(load[key] === actual[key], `${key} does not match the raw engine samples`);
  }
  for (const key of ["search_samples_us", "batch_samples_us"]) {
    const reported = load[key];
    check(reported.length === actual[key].length && actual[key].every((sample, i) => sample === reported[i]),
      `${key} does not match the raw engine samples`);
  }
  requireSuccessfulLoadSamples(actual);
  check(load.batch_items === actual.batch_items, "batch_items does not match the minimum staff count in the worker logs");
}
