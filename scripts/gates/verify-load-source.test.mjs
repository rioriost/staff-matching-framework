import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { syntheticLoadEvidence } from "./g6-evidence-metrics-fixture.mjs";
import { deriveLoadSource, encodeLoadSource, verifyLoadSource } from "./verify-load-source.mjs";

const run = "azure-run/test-1";
const header = "timeStamp,elapsed,label,success";
const search = `${header}\n1000,25,staffmatch-search,true\n`;
const batch = `${header}\n1001,71,staffmatch-batch,false\n`;

test("reads elapsed (not latency), counts failed and evaluation requests, and handles native CSV quoting", () => {
  const quoted = '\uFEFFtimeStamp,elapsed,label,success,responseMessage,Latency,extra\r\n' +
    '1002,42,"staffmatch-search",true,"text, ""quoted""\r\ncontinued",1,\r\n' +
    '1001,8,staffmatch-evaluate,false,OK,2,';
  const bytes = encodeLoadSource(run, [{ name: "a.csv", csv: quoted }, { name: "b.csv", csv: batch }]);
  const load = { requests: 3, errors: 2, search_samples_us: [42_000], batch_samples_us: [71_000] };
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

  for (const [engine, label, minimum] of [
    [0, "staffmatch-search", 500], [1, "staffmatch-batch", 30], [0, "staffmatch-evaluate", 1],
  ]) {
    const replaced = engines.map(({ name, csv }, i) => ({
      name, csv: i === engine ? csv.replace(`,${label},true`, `,${label},false`) : csv,
    }));
    assert.throws(() => verifyLoadSource(encodeLoadSource(run, replaced), {
      ...observations, load: { ...metrics, errors: 1 },
    }), new RegExp(`expected at least ${minimum} successful ${label} samples`));
  }

  const withFailure = engines.map(({ name, csv }, i) => ({
    name, csv: i === 1 ? `${csv}1300,1799,staffmatch-batch,false\n` : csv,
  }));
  assert.doesNotThrow(() => verifyLoadSource(encodeLoadSource(run, withFailure), {
    ...observations,
    load: { ...metrics, requests: metrics.requests + 1, errors: 1,
      batch_samples_us: [...metrics.batch_samples_us, 1_799_000] },
  }));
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
    assert.throws(() => deriveLoadSource(encodeLoadSource(run, [{ name: "log.csv", csv }])), expected);
  }
});

test("rejects repeated or ambiguous engine identities and duplicate files", () => {
  const bundle = (...engines) => deriveLoadSource(encodeLoadSource(run, engines));
  const first = { name: "a.csv", csv: search };
  const second = { name: "b.csv", csv: batch };
  assert.throws(() => bundle(second, first), /unique engine CSV names/);
  assert.throws(() => bundle(first, { ...second, name: first.name }), /unique engine CSV names/);
  assert.throws(() => bundle(first, { ...second, csv: first.csv }), /duplicate engine CSV contents/);
  assert.throws(() => bundle({ ...first, name: "../a.csv" }), /unique engine CSV names/);
  assert.throws(() => deriveLoadSource(Buffer.from('{"source_run":"old","source_run":"new","engines":[]}')), /duplicate keys/);
});

test("preparer preserves exact exported bytes, orders engines, and does not overwrite existing evidence", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "staffmatch-load-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const fixture = syntheticLoadEvidence(run, 10_000);
  fixture.engines[0].csv = "\uFEFF" + fixture.engines[0].csv.replaceAll("\n", "\r\n");
  for (const { name, csv } of fixture.engines) writeFileSync(join(dir, name), csv);
  const paths = fixture.engines.map(({ name }) => join(dir, name)).reverse();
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
