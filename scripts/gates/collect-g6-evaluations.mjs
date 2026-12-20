import { spawnSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { closeSync, fchmodSync, linkSync, openSync, unlinkSync, writeFileSync } from "node:fs";
import { isIPv4 } from "node:net";
import { dirname, isAbsolute, join } from "node:path";
import { pathToFileURL } from "node:url";
import { maxActorFixtureBytes, parseActorFixture } from "./audit-g6-load.mjs";
import { readBounded } from "./read-regular-file.mjs";
import { readLoadText } from "./verify-load-source.mjs";

const usage = "Usage: node scripts/gates/collect-g6-evaluations.mjs FULL_SHA FIXTURE_RUN_UUID TENANT_UUID ACTORS_CSV OUTPUT_JSON";
const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
const dnsLabel = "[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?";
const dnsName = new RegExp(`^${dnsLabel}(?:\\.${dnsLabel})*$`, "i");
const modes = new Set(["shared_rls", "deployment_stamp"]);
const verdicts = new Set(["ACCEPT", "MODIFY", "REJECT"]);
const reasons = new Set(["SKILL_FIT", "COMMUTE", "COMPENSATION", "AVAILABILITY", "VERIFIED_REQUIREMENTS"]);
const maxPgOutputBytes = 256 * 1024;
const unexpectedOutput = "Expected exactly one scoped observation per actor with distinct operator memberships.";

class CollectionError extends Error {}

function check(ok, reason) {
  if (!ok) throw new CollectionError(reason);
}

function validText(value) {
  return typeof value === "string" && value.length > 0 && value === value.trim() && !/[\x00-\x1f\x7f]/.test(value);
}

function matches(value, pattern) {
  return validText(value) && pattern.test(value);
}

function sha256(bytes) {
  return createHash("sha256").update(bytes).digest("hex");
}

function connectionConfig(env) {
  check(validText(env.PGUSER), "Set PGUSER to the authorized reader role.");
  check(matches(env.PGDATABASE, /^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,62}$/), "Set PGDATABASE to a database name, not a connection string.");
  check(matches(env.PGHOST, dnsName) && env.PGHOST.length <= 253 && /[a-z]/i.test(env.PGHOST),
    "Set PGHOST to one DNS hostname.");
  check(typeof env.PGHOSTADDR === "string" && isIPv4(env.PGHOSTADDR), "Set PGHOSTADDR to one IPv4 address.");
  const port = env.PGPORT ?? "5432";
  check(matches(port, /^[1-9][0-9]{0,4}$/) && Number(port) <= 65_535, "Set PGPORT to one PostgreSQL port.");
  for (const key of ["PGSSLROOTCERT", "PGPASSFILE"]) {
    check(validText(env[key]) && isAbsolute(env[key]), `Set ${key} to an absolute file path.`);
  }
  return {
    PATH: env.PATH,
    LC_ALL: "C",
    PGUSER: env.PGUSER,
    PGDATABASE: env.PGDATABASE,
    PGHOST: env.PGHOST.toLowerCase(),
    PGHOSTADDR: env.PGHOSTADDR,
    PGPORT: port,
    PGSSLROOTCERT: env.PGSSLROOTCERT,
    PGPASSFILE: env.PGPASSFILE,
    PGSSLMODE: "verify-full",
    PGGSSENCMODE: "disable",
    PGTARGETSESSIONATTRS: "read-write",
    PGCONNECT_TIMEOUT: "5",
  };
}

function selectObservations(tenantId, fixture) {
  // All interpolated IDs are canonical tokens from the CLI validation or the shared fixture parser.
  const values = fixture.map(({ actor, job_id, snapshot_id }) =>
    `('${actor}', '${job_id}'::uuid, '${snapshot_id}'::uuid)`).join(",\n    ");
  return `
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path = pg_catalog, pg_temp;
SET LOCAL TIME ZONE 'UTC';
SET LOCAL extra_float_digits = 3;
SET LOCAL row_security = on;
SET LOCAL statement_timeout = '10s';
SET LOCAL app.current_tenant_id = '${tenantId}';
WITH fixture (actor, job_id, snapshot_id) AS (
    VALUES ${values}
)
SELECT (extract(epoch FROM transaction_timestamp()) * 1000000)::bigint,
       p.placement_generation, p.isolation_mode,
       f.actor, s.order_id, s.snapshot_id, s.operator_id,
       encode(sha256(convert_to(to_jsonb(s)::text,'UTF8')),'hex'),
       e.verdict, e.reason_code, (extract(epoch FROM e.recorded_at) * 1000000)::bigint
FROM fixture f
JOIN matching_core.candidate_score_snapshots s
  ON s.tenant_id = '${tenantId}'::uuid AND s.snapshot_id = f.snapshot_id AND s.order_id = f.job_id
JOIN saas_control.tenants t ON t.tenant_id = s.tenant_id AND t.status = 'active'
JOIN saas_control.tenant_placements p ON p.tenant_id = s.tenant_id
JOIN matching_core.job_orders o
  ON o.tenant_id = s.tenant_id AND o.order_id = s.order_id AND o.branch_id = s.branch_id AND o.status = 'open'
JOIN matching_core.staff_profiles staff
  ON staff.tenant_id = s.tenant_id AND staff.staff_id = s.staff_id AND staff.branch_id = s.branch_id
JOIN saas_control.tenant_user_roles r
  ON r.tenant_id = s.tenant_id AND r.user_id = s.operator_id
  AND r.is_active AND r.role_code = 'tenant_operator' AND s.branch_id = ANY(r.assigned_branch_ids)
LEFT JOIN matching_core.candidate_evaluations e ON e.tenant_id = s.tenant_id AND e.snapshot_id = s.snapshot_id
ORDER BY f.actor COLLATE "C";
COMMIT;
`;
}

function micros(value) {
  const number = Number(value);
  check(Number.isSafeInteger(number) && number > 0 && String(number) === value, unexpectedOutput);
  return number;
}

function parseObservations(stdout, fixture) {
  check(typeof stdout === "string" && Buffer.byteLength(stdout) <= maxPgOutputBytes &&
    stdout.endsWith("\n"), unexpectedOutput);
  const lines = stdout.slice(0, -1).split("\n");
  check(lines.length === fixture.length, unexpectedOutput);
  let observed_us, placement;
  const operators = new Set();
  const actors = lines.map((line, index) => {
    const fields = line.split("\t");
    check(fields.length === 11, unexpectedOutput);
    const [observed, generation, mode, actor, job_id, snapshot_id, operator_id, snapshot_sha256,
      verdict, reason_code, recorded] = fields;
    if (index === 0) {
      observed_us = micros(observed);
      check(matches(generation, /^[1-9][0-9]{0,18}$/) && BigInt(generation) <= 9_223_372_036_854_775_807n &&
        modes.has(mode), unexpectedOutput);
      placement = { generation, mode };
    }
    const expected = fixture[index];
    check(observed === String(observed_us) && generation === placement.generation && mode === placement.mode &&
      actor === expected.actor && job_id === expected.job_id && snapshot_id === expected.snapshot_id &&
      matches(operator_id, uuid) && !operators.has(operator_id) && matches(snapshot_sha256, /^[0-9a-f]{64}$/),
    unexpectedOutput);
    operators.add(operator_id);
    let evaluation = null;
    if (verdict !== "" || reason_code !== "" || recorded !== "") {
      check(verdicts.has(verdict) && reasons.has(reason_code), unexpectedOutput);
      evaluation = { verdict, reason_code, recorded_us: micros(recorded) };
    }
    return { actor, job_id, snapshot_id, operator_id, snapshot_sha256, evaluation };
  });
  return { observed_us, placement, actors };
}

function publish(report, outputJson) {
  // Publish only the complete report, even if the destination appears during collection.
  const staged = join(dirname(outputJson), `.g6-evaluations-${randomUUID()}`);
  let created = false;
  try {
    const fd = openSync(staged, "wx", 0o600);
    created = true;
    try {
      fchmodSync(fd, 0o600);
      writeFileSync(fd, `${JSON.stringify(report)}\n`);
    } finally {
      closeSync(fd);
    }
    linkSync(staged, outputJson);
  } finally {
    if (created) unlinkSync(staged);
  }
}

export function collectG6Evaluations(commit, fixtureRun, tenantId, actorsCsv, outputJson, {
  env = process.env, run = spawnSync,
} = {}) {
  check(matches(commit, /^[0-9a-f]{40}(?:[0-9a-f]{24})?$/) && matches(fixtureRun, uuid) && matches(tenantId, uuid) &&
    typeof actorsCsv === "string" && actorsCsv.length > 0 && typeof outputJson === "string" && outputJson.length > 0, usage);
  const connection = connectionConfig(env);
  let bytes, fixture;
  try {
    bytes = readBounded(actorsCsv, maxActorFixtureBytes, "actor fixture");
    fixture = parseActorFixture(readLoadText(bytes, "actor fixture"));
  } catch {
    throw new CollectionError("Expected a bounded, valid standard G6 actor fixture.");
  }
  const postgresFailure = "PostgreSQL observation failed; check the TLS endpoint and reader role.";
  let result;
  try {
    result = run("psql", ["-XAtqw", "-v", "ON_ERROR_STOP=1", "-F", "\t"], {
      env: connection, input: selectObservations(tenantId, fixture), stdio: ["pipe", "pipe", "ignore"],
      encoding: "utf8", timeout: 15_000, killSignal: "SIGKILL", maxBuffer: maxPgOutputBytes,
    });
  } catch {
    throw new CollectionError(postgresFailure);
  }
  check(result?.status === 0 && !result.error && !result.signal, postgresFailure);
  const report = {
    schema: 1, candidate_commit: commit, fixture_run: fixtureRun, tenant_id: tenantId,
    actors_sha256: sha256(bytes),
    db_target_sha256: sha256(JSON.stringify({
      host: connection.PGHOST, address: connection.PGHOSTADDR, port: Number(connection.PGPORT), database: connection.PGDATABASE,
    })),
    ...parseObservations(result.stdout, fixture),
  };
  try {
    publish(report, outputJson);
  } catch (error) {
    throw new CollectionError(error.code === "EEXIST" ? "The observation destination already exists." :
      "Cannot publish the observation to a new private file.");
  }
  return report;
}

if (import.meta.main ?? (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href)) {
  try {
    const args = process.argv.slice(2);
    check(args.length === 5, usage);
    collectG6Evaluations(...args);
  } catch (error) {
    console.error(`[FAIL] G6 evaluation collector: ${error instanceof CollectionError ? error.message : "Unexpected failure."}`);
    process.exitCode = 1;
  }
}
