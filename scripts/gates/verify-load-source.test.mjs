import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { syntheticLoadEvidence, syntheticLoadWorkerLog } from "./g6-evidence-metrics-fixture.mjs";
import { deriveLoadSource, encodeLoadSource, verifyLoadSource } from "./verify-load-source.mjs";

const run = "azure-run/test-1";
const header = "timeStamp,elapsed,label,success";
const search = `${header}\n1000,25,staffmatch-search,true\n`;
const batch = `${header}\n1001,71,staffmatch-batch,false\n`;
const engine = (name, csv, worker_log = "") => ({ name, csv, worker_log });
const marker = (started_ms, elapsed_ms, candidate_staff) => syntheticLoadWorkerLog([
  { started_ms, elapsed_ms, candidate_staff },
]);

test("reads elapsed (not latency), counts failed and evaluation requests, and handles native CSV quoting", () => {
  const quoted = '\uFEFFtimeStamp,elapsed,label,success,responseMessage,Latency,extra\r\n' +
    '1002,42,"staffmatch-search",true,"text, ""quoted""\r\ncontinued",1,\r\n' +
    '1001,8,staffmatch-evaluate,false,OK,2,';
  const bytes = encodeLoadSource(run, [engine("a.csv", quoted), engine("b.csv", batch)]);
  const load = { requests: 3, errors: 2, search_samples_us: [42_000], batch_samples_us: [71_000], batch_items: null };
  assert.deepEqual(deriveLoadSource(bytes), {
    source_run: run, ...load,
    successful_samples: { "staffmatch-search": 1, "staffmatch-evaluate": 0, "staffmatch-batch": 0 },
    first_sample_ms: 1001, last_sample_end_ms: 1072,
  });
});

test("qualifies only successful workload counts without removing failures from timing or error totals", () => {
  const started = 1000;
  const { engines, metrics } = syntheticLoadEvidence(run, started);
  const observations = { load: metrics, sourceRun: run, start: started, end: started + 3000 };
  const original = encodeLoadSource(run, engines);
  assert.doesNotThrow(() => verifyLoadSource(original, observations));
  assert.throws(() => verifyLoadSource(original, { ...observations, end: started + 2077 }), /signed observation window/);

  for (const [index, label, minimum] of [
    [0, "staffmatch-search", 500], [1, "staffmatch-batch", 30], [0, "staffmatch-evaluate", 1],
  ]) {
    const replaced = engines.map(({ name, csv, worker_log }, i) => ({
      name, csv: i === index ? csv.replace(`,${label},true`, `,${label},false`) : csv,
      worker_log: i === index && label === "staffmatch-batch" ? worker_log.slice(worker_log.indexOf("\n") + 1) : worker_log,
    }));
    assert.throws(() => verifyLoadSource(encodeLoadSource(run, replaced), {
      ...observations, load: { ...metrics, errors: 1 },
    }), new RegExp(`expected at least ${minimum} successful ${label} samples`));
  }

  const withFailure = engines.map(({ name, csv, worker_log }, i) => ({
    name, worker_log, csv: i === 1 ? `${csv}1300,1799,staffmatch-batch,false\n` : csv,
  }));
  assert.doesNotThrow(() => verifyLoadSource(encodeLoadSource(run, withFailure), {
    ...observations,
    load: { ...metrics, requests: metrics.requests + 1, errors: 1,
      batch_samples_us: [...metrics.batch_samples_us, 1_799_000] },
  }));
});

test("matches duplicate timing pairs per engine and derives the exact minimum distinct staff count", () => {
  const csv = `${header}\n1001,71,staffmatch-batch,true\n1001,71,staffmatch-batch,true\n`;
  const c = marker(1001, 71, 10_000);
  const d = marker(1001, 71, 25_000);
  const derive = (workerLog) => deriveLoadSource(encodeLoadSource(run, [engine("a.csv", csv, workerLog)]));
  assert.equal(derive(`unrelated log\r\n${d}${c}`.replaceAll(/\r?\n/g, "\r\n")).batch_items, 10_000);
  assert.throws(() => derive(c), /missing batch markers/);
  assert.throws(() => derive(c + d + c), /no unmatched successful batch sample/);
  assert.throws(() => derive(c + marker(1001, 70, 25_000)), /no unmatched successful batch sample/);
  assert.throws(() => derive(c + marker(1001, 71, 25_001)), /candidate_staff is outside/);
  assert.throws(() => derive(c + marker(1001, 71, 9999)), /candidate_staff is outside/);
  assert.throws(() => derive(c + d.trimEnd() + " injected"), /malformed batch marker/);

  const wrongEngine = encodeLoadSource(run, [engine("a.csv", search, c), engine("b.csv", csv, d)]);
  assert.throws(() => deriveLoadSource(wrongEngine), /engine 1: batch marker has no unmatched successful batch sample/);
  assert.throws(() => deriveLoadSource(encodeLoadSource(run, [engine("a.csv", batch, c)])), /no unmatched successful batch sample/);
  const fixture = syntheticLoadEvidence(run, 1000);
  assert.equal(deriveLoadSource(fixture.bytes).batch_items, fixture.metrics.batch_items);
});

test("rejects ambiguous CSV and aggregated or unclassified samples instead of dropping rows", () => {
  for (const [csv, expected] of [
    [`${header},success\n1000,20,staffmatch-search,true,true`, /duplicate CSV header/],
    [`${header.replace("elapsed", "Latency")}\n1000,20,staffmatch-search,true`, /missing JMeter CSV columns/],
    [`${header},SampleCount\n1000,20,staffmatch-search,true,2`, /grouped samples/],
    [`${header}\n1000,20,unknown,true`, /unexpected sampler label/],
    [`${header}\n1000,20,staffmatch-search,TRUE`, /invalid success flag/],
    [`${header}\n1000,2e1,staffmatch-search,true`, /invalid elapsed/],
    [`${header}\n9007199254740990,20,staffmatch-search,true`, /cannot be represented exactly/],
    [`${header}\n1000,20,staffmatch-search,"true`, /unclosed quoted CSV field/],
    [`${header}\n1000,20,staffmatch-search,"true"x`, /after quoted CSV field/],
    [`${header}\n1000,20,staffmatch-search`, /field count/],
    [`${header}\n`, /no samples/],
  ]) {
    assert.throws(() => deriveLoadSource(encodeLoadSource(run, [engine("log.csv", csv)])), expected);
  }
});

test("rejects repeated or ambiguous engine identities and duplicate files", () => {
  const bundle = (...engines) => deriveLoadSource(encodeLoadSource(run, engines));
  const first = engine("a.csv", search);
  const second = engine("b.csv", batch);
  assert.throws(() => bundle(second, first), /unique engine CSV names/);
  assert.throws(() => bundle(first, { ...second, name: first.name }), /unique engine CSV names/);
  assert.throws(() => bundle(first, { ...second, csv: first.csv }), /duplicate engine CSV contents/);
  assert.throws(() => bundle({ ...first, name: "../a.csv" }), /unique engine CSV names/);
  assert.throws(() => bundle({ name: "a.csv", csv: search }), /one worker log per CSV/);
  assert.throws(() => deriveLoadSource(Buffer.from('{"source_run":"old","source_run":"new","engines":[]}')), /duplicate keys/);
});

test("preparer preserves exact exported bytes, orders engines, and does not overwrite existing evidence", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "staffmatch-load-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const fixture = syntheticLoadEvidence(run, 10_000);
  fixture.engines[0].csv = "\uFEFF" + fixture.engines[0].csv.replaceAll("\n", "\r\n");
  fixture.engines[1].worker_log = fixture.engines[1].worker_log.replaceAll("\n", "\r\n");
  const paths = [...fixture.engines].reverse().flatMap(({ name, csv, worker_log }) => {
    const csvFile = join(dir, name);
    const logFile = join(dir, `${name}.worker.log`);
    writeFileSync(csvFile, csv);
    writeFileSync(logFile, worker_log);
    return [csvFile, logFile];
  });
  const result = () => spawnSync(process.execPath, ["scripts/gates/prepare-load-source.mjs", run, dir, ...paths],
    { encoding: "utf8", timeout: 10_000 });
  const evaluation = join(dir, fixture.engines[0].name);
  const originalCsv = fixture.engines[0].csv;
  writeFileSync(evaluation, originalCsv.replace(",staffmatch-evaluate,true", ",staffmatch-evaluate,false"));
  const failed = result();
  assert.equal(failed.status, 1);
  assert.match(failed.stderr, /expected at least 1 successful staffmatch-evaluate samples/);
  assert.equal(failed.stdout, "");
  writeFileSync(evaluation, originalCsv);
  const initial = result();
  assert.equal(initial.status, 0, initial.stderr);
  assert.match(initial.stderr, /^\[UNSIGNED\]/);
  assert.deepEqual(JSON.parse(initial.stdout), fixture.metrics);
  const evidence = join(dir, "load.evidence");
  const source = readFileSync(evidence);
  assert.deepEqual(JSON.parse(source).engines, fixture.engines);
  const repeated = result();
  assert.equal(repeated.status, 1);
  assert.match(repeated.stderr, /EEXIST/);
  assert.equal(repeated.stdout, "");
  assert.deepEqual(readFileSync(evidence), source);
});
