import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { maxActorFixtureBytes } from "./audit-g6-load.mjs";
import { collectG6Evaluations } from "./collect-g6-evaluations.mjs";

const commit = "1".repeat(40);
const fixtureRun = "fa600000-0000-4000-8000-000000000001";
const tenant = "fa600000-0000-4000-8000-000000000002";
const cli = fileURLToPath(new URL("./collect-g6-evaluations.mjs", import.meta.url));
const pgEnv = {
  PATH: "/usr/bin", PGUSER: "g6_reader", PGDATABASE: "staffmatch", PGHOST: "Pg.G6.Example",
  PGHOSTADDR: "10.1.2.3", PGSSLROOTCERT: "/fixtures/root.crt", PGPASSFILE: "/fixtures/pgpass",
};
const observed = 1_800_000_000_000_321;
const recorded = 1_800_000_000_000_123;
const fixtureId = (i, kind) => `${kind}0000000-0000-4000-8000-${String(i + 1).padStart(12, "0")}`;
const fixture = Array.from({ length: 500 }, (_, i) => ({
  actor: String(i).padStart(3, "0"), job_id: fixtureId(i, "a"), snapshot_id: fixtureId(i, "b"),
  operator_id: fixtureId(i, "c"), snapshot_sha256: createHash("sha256").update(String(i)).digest("hex"),
}));
const fixtureBytes = Buffer.from(fixture.map(({ actor, job_id, snapshot_id }) =>
  `${actor},${job_id},${snapshot_id}\r\n`).join(""));

function paths(t) {
  const dir = `.g6-evaluations-test-${randomUUID()}`;
  mkdirSync(dir, { mode: 0o700 });
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const csv = join(dir, "actors.csv");
  writeFileSync(csv, fixtureBytes);
  return { dir, csv, output: join(dir, "observation.json") };
}

function rows({ generation = "42", mode = "shared_rls", evaluated = false } = {}) {
  return fixture.map(({ actor, job_id, snapshot_id, operator_id, snapshot_sha256 }) =>
    [observed, generation, mode, actor, job_id, snapshot_id, operator_id, snapshot_sha256,
      ...(evaluated ? ["ACCEPT", "VERIFIED_REQUIREMENTS", recorded] : ["", "", ""])]);
}

function wire(records) {
  return `${records.map((fields) => fields.join("\t")).join("\n")}\n`;
}

test("collects all actors in a private compact report using only the pinned TLS environment and scoped reads", (t) => {
  const { dir, csv, output } = paths(t);
  const report = collectG6Evaluations(commit, fixtureRun, tenant, csv, output, {
    env: {
      ...pgEnv, PGSSLMODE: "disable", PGOPTIONS: "unrelated", PGSERVICE: "unrelated", PGOPTIONSFILE: "/ignored",
      PGTARGETSESSIONATTRS: "any", PGGSSENCMODE: "require", PGCONNECT_TIMEOUT: "0", PGCLIENTENCODING: "unrelated",
      PGPASSWORD: "unused-test-value", PGSERVICEFILE: "/ignored", LC_ALL: "unrelated", HOME: "/ignored",
    },
    run: (command, args, options) => {
      assert.equal(command, "psql");
      assert.deepEqual(args, ["-XAtqw", "-v", "ON_ERROR_STOP=1", "-F", "\t"]);
      assert.equal(options.shell ?? false, false);
      assert.deepEqual(options.stdio, ["pipe", "pipe", "ignore"]);
      assert.ok(options.timeout > 0 && options.maxBuffer > 0);
      assert.deepEqual(options.env, {
        ...pgEnv, LC_ALL: "C", PGPORT: "5432", PGHOST: "pg.g6.example", PGSSLMODE: "verify-full",
        PGGSSENCMODE: "disable", PGTARGETSESSIONATTRS: "read-write", PGCONNECT_TIMEOUT: "5",
      });
      assert.match(options.input, /BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;/);
      assert.match(options.input, /SET LOCAL TIME ZONE 'UTC';/);
      assert.ok(options.input.includes(`SET LOCAL app.current_tenant_id = '${tenant}';`));
      assert.match(options.input, /JOIN saas_control\.tenants .*t\.status = 'active'/);
      assert.match(options.input, /JOIN saas_control\.tenant_placements .*p\.tenant_id = s\.tenant_id/);
      assert.match(options.input, /s\.snapshot_id = f\.snapshot_id AND s\.order_id = f\.job_id/);
      assert.match(options.input, /o\.branch_id = s\.branch_id AND o\.status = 'open'/);
      assert.match(options.input, /r\.is_active AND r\.role_code = 'tenant_operator' AND s\.branch_id = ANY\(r\.assigned_branch_ids\)/);
      assert.match(options.input, /LEFT JOIN matching_core\.candidate_evaluations e ON e\.tenant_id = s\.tenant_id AND e\.snapshot_id = s\.snapshot_id/);
      assert.match(options.input, /encode\(sha256\(convert_to\(to_jsonb\(s\)::text,'UTF8'\)\),'hex'\)/);
      assert.match(options.input, /extract\(epoch FROM transaction_timestamp\(\)\) \* 1000000/);
      assert.match(options.input, /extract\(epoch FROM e\.recorded_at\) \* 1000000/);
      assert.ok(!options.input.includes(fixtureRun) && !options.input.includes(pgEnv.PGUSER));
      return { status: 0, stdout: wire(rows()) };
    },
  });
  assert.deepEqual(report, {
    schema: 1, candidate_commit: commit, fixture_run: fixtureRun, tenant_id: tenant,
    actors_sha256: createHash("sha256").update(fixtureBytes).digest("hex"),
    db_target_sha256: createHash("sha256").update('{"host":"pg.g6.example","address":"10.1.2.3","port":5432,"database":"staffmatch"}').digest("hex"),
    observed_us: observed, placement: { generation: "42", mode: "shared_rls" },
    actors: fixture.map((row) => ({ ...row, evaluation: null })),
  });
  assert.equal(statSync(output).mode & 0o777, 0o600);
  assert.equal(readFileSync(output, "utf8"), `${JSON.stringify(report)}\n`);

  const after = collectG6Evaluations(commit, fixtureRun, tenant, csv, join(dir, "after.json"), {
    env: { ...pgEnv, PGHOST: "pg.g6.example", PGPORT: "5432", PGUSER: "another_reader", PGPASSFILE: "/other/pgpass" },
    run: () => ({ status: 0, stdout: wire(rows({ generation: "9223372036854775807", mode: "deployment_stamp", evaluated: true })) }),
  });
  assert.equal(after.db_target_sha256, report.db_target_sha256);
  assert.deepEqual(after.placement, { generation: "9223372036854775807", mode: "deployment_stamp" });
  assert.deepEqual(after.actors[499].evaluation, { verdict: "ACCEPT", reason_code: "VERIFIED_REQUIREMENTS", recorded_us: recorded });
});

test("invalid connection, identifiers and bounded fixture never start a query or write output", (t) => {
  const { dir, csv, output } = paths(t);
  const run = () => assert.fail("invalid input reached psql");
  for (const [settings, message] of [
    [{ PGHOST: "g6.example,other.example" }, /PGHOST/],
    [{ PGHOST: "/some/socket" }, /PGHOST/],
    [{ PGHOSTADDR: "10.1.2.3,10.1.2.4" }, /PGHOSTADDR/],
    [{ PGPORT: "05432" }, /PGPORT/],
    [{ PGDATABASE: "postgresql://elsewhere/postgres" }, /PGDATABASE/],
    [{ PGDATABASE: "host=elsewhere" }, /PGDATABASE/],
    [{ PGSSLROOTCERT: "relative.crt" }, /PGSSLROOTCERT/],
    [{ PGPASSFILE: "/fixture/\nunsafe" }, /PGPASSFILE/],
  ]) {
    assert.throws(() => collectG6Evaluations(commit, fixtureRun, tenant, csv, output, { env: { ...pgEnv, ...settings }, run }),
      message);
  }
  for (const [revision, runId, tenantId] of [
    ["abc123", fixtureRun, tenant], [commit, `${fixtureRun}\n`, tenant], [commit, fixtureRun, `${tenant}'`],
  ]) {
    assert.throws(() => collectG6Evaluations(revision, runId, tenantId, csv, output, { env: pgEnv, run }), /FULL_SHA/);
  }
  for (const invalid of [
    Buffer.alloc(maxActorFixtureBytes + 1), Buffer.from([255]),
    fixtureBytes.toString().replace(fixture[0].job_id, "unvalidated'"),
  ]) {
    writeFileSync(csv, invalid);
    assert.throws(() => collectG6Evaluations(commit, fixtureRun, tenant, csv, output, { env: pgEnv, run }), /bounded, valid/);
  }
  assert.deepEqual(readdirSync(dir), ["actors.csv"]);
});

test("fails closed on unsuccessful or malformed observations, even after receiving valid rows", (t) => {
  const { dir, csv, output } = paths(t);
  const valid = wire(rows());
  const changed = (column, replacement, row = 0) => {
    const records = rows({ evaluated: true });
    records[row][column] = replacement;
    return wire(records);
  };
  for (const stdout of [
    valid.slice(0, -1), wire(rows().slice(1)), wire([...rows(), rows()[499]]), `unexpected output\n${valid}`,
    `${"x".repeat(512 * 1024)}\n`, changed(0, "9007199254740992"), changed(0, observed + 1, 499),
    wire(rows({ generation: "9223372036854775808" })), changed(2, "wrong-mode"),
    changed(4, fixture[1].job_id), changed(5, fixture[0].snapshot_id, 499), changed(6, fixture[0].operator_id, 499),
    changed(7, "not-a-hash"), changed(8, "UNKNOWN"), changed(9, "unvalidated text"), changed(10, ""),
  ]) {
    assert.throws(() => collectG6Evaluations(commit, fixtureRun, tenant, csv, output, {
      env: pgEnv, run: () => ({ status: 0, stdout }),
    }), /one scoped observation/);
  }
  for (const result of [
    { status: 2, stdout: valid, stderr: "internal details" },
    { status: null, stdout: valid, error: new Error("internal details") },
    { status: 0, stdout: valid, signal: "SIGTERM" },
  ]) {
    assert.throws(() => collectG6Evaluations(commit, fixtureRun, tenant, csv, output, {
      env: pgEnv, run: () => result,
    }), /^Error: PostgreSQL observation failed; check the TLS endpoint and reader role\.$/);
  }
  assert.deepEqual(readdirSync(dir), ["actors.csv"]);
});

test("does not replace a destination created during collection or leave a staged file", (t) => {
  const { dir, csv, output } = paths(t);
  assert.throws(() => collectG6Evaluations(commit, fixtureRun, tenant, csv, output, {
    env: pgEnv,
    run: () => {
      writeFileSync(output, "keep original");
      return { status: 0, stdout: wire(rows()) };
    },
  }), /destination already exists/);
  assert.equal(readFileSync(output, "utf8"), "keep original");
  assert.deepEqual(readdirSync(dir).sort(), ["actors.csv", "observation.json"]);
});

test("CLI failure never leaks SQL, identifiers, or native diagnostics", (t) => {
  const { dir, csv, output } = paths(t);
  writeFileSync(join(dir, "psql"), `#!/bin/sh
/bin/cat >/dev/null
printf '%s\\n' 'native details ${fixtureRun} SQL password-like-fixture' >&2
exit 1
`, { mode: 0o700 });
  const result = spawnSync(process.execPath, [cli, commit, fixtureRun, tenant, csv, output], {
    env: { ...pgEnv, PATH: resolve(dir) }, encoding: "utf8", timeout: 5_000,
  });
  assert.equal(result.status, 1);
  assert.equal(result.stdout, "");
  assert.equal(result.stderr,
    "[FAIL] G6 evaluation collector: PostgreSQL observation failed; check the TLS endpoint and reader role.\n");
  assert.equal(existsSync(output), false);
});
