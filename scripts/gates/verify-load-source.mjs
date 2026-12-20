import { createHash } from "node:crypto";

export const maxLoadSourceBytes = 64 * 1024 ** 2;
export const minSearchSamples = 500;
export const minBatchSamples = 30;
const decode = (bytes) => new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(bytes);
const runPattern = /^[A-Za-z0-9][A-Za-z0-9_.:/-]{0,199}$/;
const enginePattern = /^[A-Za-z0-9][A-Za-z0-9_.-]{0,119}\.csv$/;
const labels = ["staffmatch-search", "staffmatch-evaluate", "staffmatch-batch"];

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

function collectEngine(text, ordinal, result) {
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
    if (row[success] === "false") result.errors++;
    else result.successful_samples[row[label]]++;
    if (row[label] === "staffmatch-search") result.search_samples_us.push(ms * 1000);
    if (row[label] === "staffmatch-batch") result.batch_samples_us.push(ms * 1000);
  }
  check(result.requests > initialRequests, `${location}: no samples`);
}

export function encodeLoadSource(source_run, engines) {
  const bytes = Buffer.from(JSON.stringify({ source_run, engines }));
  check(bytes.length <= maxLoadSourceBytes, "source exceeds the 64 MiB limit");
  return bytes;
}

export function readLoadCsv(bytes) {
  try {
    return decode(bytes);
  } catch {
    throw new Error("G6 load source: CSV is not valid UTF-8");
  }
}

export function deriveLoadSource(bytes) {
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
  const result = { requests: 0, errors: 0, search_samples_us: [], batch_samples_us: [],
    successful_samples: Object.fromEntries(labels.map((label) => [label, 0])),
    first_sample_ms: Infinity, last_sample_end_ms: 0 };
  const digests = new Set();
  let lastEngine = "";
  for (const [index, engine] of engines.entries()) {
    check(hasKeys(engine, ["name", "csv"]) && typeof engine.name === "string" &&
      enginePattern.test(engine.name) && engine.name > lastEngine && engine.name.endsWith(".csv") &&
      typeof engine.csv === "string", "expected unique engine CSV names in ascending byte order");
    check(engine.csv.isWellFormed(), `engine ${index + 1}: CSV text is not valid Unicode`);
    lastEngine = engine.name;
    const digest = createHash("sha256").update(engine.csv).digest("hex");
    check(!digests.has(digest), "duplicate engine CSV contents");
    digests.add(digest);
    collectEngine(engine.csv, index + 1, result);
  }
  return { source_run, ...result };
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
}
