import { spawnSync } from "node:child_process";
import { lookup } from "node:dns/promises";
import { isIPv4 } from "node:net";
import { isAbsolute } from "node:path";
import { pathToFileURL } from "node:url";

const label = "[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?";
const readWriteHost = new RegExp(`^${label}\\.rw\\.${label}\\.${label}\\.horizondb\\.azure\\.com$`, "i");
const usage = "Usage: node scripts/gates/collect-horizondb-runtime.mjs FULL_SHA READ_WRITE_FQDN PRIVATE_ENDPOINT_IPV4";

function check(condition, message) {
  if (!condition) throw new Error(message);
}

function postgresEnv(env, fqdn, address) {
  for (const key of ["PGUSER", "PGDATABASE"]) {
    check(typeof env[key] === "string" && env[key].trim() && !/[\x00-\x1f\x7f]/.test(env[key]),
      `Set ${key} for the runtime probe.`);
  }
  check(!/=|^postgres(?:ql)?:\/\//i.test(env.PGDATABASE), "PGDATABASE must be a database name, not a connection string.");
  for (const key of ["PGSSLROOTCERT", "PGPASSFILE"]) {
    check(typeof env[key] === "string" && isAbsolute(env[key]) && !/[\x00-\x1f\x7f]/.test(env[key]),
      `Set ${key} to an absolute file path.`);
  }
  const port = env.PGPORT ?? "5432";
  check(typeof port === "string" && /^[1-9]\d{0,4}$/.test(port) && String(Number(port)) === port &&
    Number(port) <= 65_535, "PGPORT must be a single PostgreSQL port.");
  return {
    PATH: env.PATH,
    LC_ALL: "C",
    PGUSER: env.PGUSER,
    PGDATABASE: env.PGDATABASE,
    PGSSLROOTCERT: env.PGSSLROOTCERT,
    PGPASSFILE: env.PGPASSFILE,
    PGPORT: port,
    // Keep the FQDN for certificate validation while connecting only to the observed address.
    PGHOST: fqdn,
    PGHOSTADDR: address,
    PGSSLMODE: "verify-full",
    PGGSSENCMODE: "disable",
    PGTARGETSESSIONATTRS: "read-write",
    PGCONNECT_TIMEOUT: "5",
  };
}

export async function collectHorizonDbRuntime(commit, fqdn, address, {
  env = process.env, resolve = lookup, run = spawnSync,
} = {}) {
  check(typeof commit === "string" && [40, 64].includes(commit.length) && /^[a-f0-9]+$/.test(commit) &&
    typeof fqdn === "string" && fqdn === fqdn.trim() && readWriteHost.test(fqdn) && isIPv4(address), usage);
  const connection = postgresEnv(env, fqdn, address);
  const answers = await resolve(`${fqdn}.`, { all: true });
  const resolved = [...new Set(answers.map(({ address: ip }) => ip))];
  check(resolved.length === 1 && resolved[0] === address,
    "The runtime resolver must return only the expected Private Endpoint IPv4 address.");

  const result = run("psql", ["-XAtqw", "-v", "ON_ERROR_STOP=1", "-c", "SELECT 1;"], {
    env: connection, stdio: ["ignore", "pipe", "ignore"], encoding: "utf8", timeout: 15_000, maxBuffer: 8_192,
  });
  check(!result.error, `Cannot run the PostgreSQL TLS probe (${result.error?.code ?? "process error"}).`);
  check(result.status === 0 && result.stdout === "1\n",
    `PostgreSQL verify-full probe failed (${result.signal ?? `exit ${result.status}`}); check the endpoint, CA, and probe role.`);
  return {
    kind: "horizondb_runtime_private_path_probe",
    candidate_commit: commit,
    observed_at: new Date().toISOString(),
    read_write_fqdn: fqdn,
    private_endpoint_ipv4: address,
    resolved_addresses: resolved,
    port: Number(connection.PGPORT),
    certificate_verification: connection.PGSSLMODE,
    read_only_query: "SELECT 1",
  };
}

if (import.meta.main ?? (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href)) {
  try {
    const args = process.argv.slice(2);
    check(args.length === 3, usage);
    process.stdout.write(`${JSON.stringify(await collectHorizonDbRuntime(...args))}\n`);
    console.error("[UNSIGNED] Runtime DNS and TLS probe only; ARM provenance and release admission were not verified.");
  } catch (error) {
    console.error(`[FAIL] HorizonDB runtime probe: ${error.message}`);
    process.exitCode = 1;
  }
}
