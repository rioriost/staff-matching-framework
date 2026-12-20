import assert from "node:assert/strict";
import { test } from "node:test";
import { collectHorizonDbRuntime } from "./collect-horizondb-runtime.mjs";

const commit = "1".repeat(40);
const fqdn = "g6-cluster.rw.cluster-id.japaneast.horizondb.azure.com";
const address = "10.1.2.3";
const env = {
  PATH: "/usr/bin", PGUSER: "probe-role", PGDATABASE: "staffmatch", PGPORT: "5433",
  PGSSLROOTCERT: "/test/root.crt", PGPASSFILE: "/test/pgpass",
};
const resolve = async () => [{ address, family: 4 }];

test("pins the TLS connection to the runtime DNS result and excludes inherited libpq overrides", async () => {
  const report = await collectHorizonDbRuntime(commit, fqdn, address, {
    env: {
      ...env, PGHOST: "unrelated", PGHOSTADDR: "10.0.0.5", PGSSLMODE: "disable", PGGSSENCMODE: "require",
      PGTARGETSESSIONATTRS: "any", PGSERVICE: "unrelated", PGSERVICEFILE: "/test/service",
      PGPASSWORD: "unused-test-value", PGOPTIONS: "-c default_transaction_read_only=on",
    },
    resolve: async (name, options) => {
      assert.equal(name, `${fqdn}.`);
      assert.deepEqual(options, { all: true });
      return resolve();
    },
    run: (command, args, options) => {
      assert.equal(command, "psql");
      assert.deepEqual(args, ["-XAtqw", "-v", "ON_ERROR_STOP=1", "-c", "SELECT 1;"]);
      assert.deepEqual(options.env, {
        ...env, LC_ALL: "C", PGHOST: fqdn, PGHOSTADDR: address, PGSSLMODE: "verify-full",
        PGGSSENCMODE: "disable", PGTARGETSESSIONATTRS: "read-write", PGCONNECT_TIMEOUT: "5",
      });
      return { status: 0, stdout: "1\n" };
    },
  });
  const { observed_at, ...details } = report;
  assert.equal(new Date(observed_at).toISOString(), observed_at);
  assert.deepEqual(details, {
    kind: "horizondb_runtime_private_path_probe", candidate_commit: commit, read_write_fqdn: fqdn,
    private_endpoint_ipv4: address, resolved_addresses: [address], port: 5433,
    certificate_verification: "verify-full", read_only_query: "SELECT 1",
  });
});

test("refuses ambiguous destination and login inputs before resolving or connecting", async () => {
  const unexpected = () => assert.fail("invalid inputs must not trigger DNS or PostgreSQL");
  for (const [sha, host, ip, config, message] of [
    [`${commit}\n`, fqdn, address, env, /FULL_SHA/],
    [commit, fqdn.replace(".rw.", ".ro."), address, env, /READ_WRITE_FQDN/],
    [commit, `${fqdn},other.example`, address, env, /READ_WRITE_FQDN/],
    [commit, fqdn, `${address},10.1.2.4`, env, /PRIVATE_ENDPOINT_IPV4/],
    [commit, fqdn, address, { ...env, PGDATABASE: "sslmode=disable" }, /database name/],
    [commit, fqdn, address, { ...env, PGDATABASE: "postgresql://elsewhere/postgres" }, /database name/],
    [commit, fqdn, address, { ...env, PGPORT: "5432,5433" }, /single PostgreSQL port/],
    [commit, fqdn, address, { ...env, PGSSLROOTCERT: "root.crt" }, /absolute file path/],
  ]) {
    await assert.rejects(collectHorizonDbRuntime(sha, host, ip,
      { env: config, resolve: unexpected, run: unexpected }), message);
  }
});

test("refuses a native error, timeout or unexpected SQL result instead of producing evidence", async () => {
  for (const [result, message] of [
    [{ status: 2, stdout: "1\n" }, /verify-full probe failed \(exit 2\)/],
    [{ status: 0, stdout: "2\n" }, /verify-full probe failed/],
    [{ error: { code: "ETIMEDOUT" }, status: null }, /Cannot run the PostgreSQL TLS probe \(ETIMEDOUT\)/],
  ]) {
    await assert.rejects(collectHorizonDbRuntime(commit, fqdn, address, { env, resolve, run: () => result }), message);
  }
});
