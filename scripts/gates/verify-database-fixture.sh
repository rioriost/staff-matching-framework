#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
if [[ "${1:-}" == stamp-replication ]]; then
  oracle="${2:?Pass the generated Stamp publication oracle}"
  if [[ -n "${STAFFMATCH_TEST_STAMP_POSTGRES_IMAGE:-}" ]]; then
    exec docker run --rm --network none --user postgres --entrypoint bash \
      --mount "type=bind,src=$PWD,dst=/workspace,readonly" \
      --mount "type=bind,src=$oracle,dst=/stamp-oracle.json,readonly" \
      "$STAFFMATCH_TEST_STAMP_POSTGRES_IMAGE" /workspace/scripts/gates/verify-stamp-replication.sh /stamp-oracle.json
  fi
  exec bash scripts/gates/verify-stamp-replication.sh "$oracle"
fi
dsn="${TEST_DATABASE_URL:?Set TEST_DATABASE_URL to the disposable PostgreSQL fixture URI}"
stamp_source=staffmatch_ci_stamp_source
stamp_target=staffmatch_ci_stamp_target

fixture_dsn() {
  node -e '
    const url = new URL(process.argv[1]);
    if (!/^postgres(?:ql)?:$/.test(url.protocol) || url.searchParams.has("dbname")) {
      throw new Error("Use a PostgreSQL fixture URI with the database in its path");
    }
    if (url.pathname === `/${process.argv[2]}`) throw new Error("Use the main fixture, not a cutover database");
    url.pathname = `/${process.argv[2]}`;
    process.stdout.write(url.href);
  ' "$dsn" "$1"
}

audit_cutover() {
  local database=staffmatch_ci_pre_027 cutover_dsn chain digest file
  cutover_dsn="$(fixture_dsn "$database")"
  chain=db/migrations/027_link_pii_access_audit_ledger.sql
  digest=db/migrations/029_hash_pii_access_audit_chain.sql
  psql -Xq "$dsn" -v ON_ERROR_STOP=1 -c "CREATE DATABASE $database"
  for file in db/migrations/*.sql; do
    [[ "$file" != "$chain" ]] || break
    psql -Xq "$cutover_dsn" -v ON_ERROR_STOP=1 -f "$file"
  done
  TEST_DATABASE_URL="$cutover_dsn" psql -Xq "$cutover_dsn" -v ON_ERROR_STOP=1 \
    -v "audit_chain_migration_file=$chain" -v "audit_digest_migration_file=$digest" \
    -f db/tests/pii_audit_chain_cutover.sql
  psql -Xq "$dsn" -v ON_ERROR_STOP=1 \
    -c "DROP DATABASE $database" \
    -c 'DROP ROLE staffmatch_audit_cutover_owner, staffmatch_audit_cutover_caller'
}

stamp_cutover() {
  local endpoint file
  export STAMP_CUTOVER_ORACLE_PATH="${1:?Pass the generated Stamp cutover oracle}"
  export STAMP_SOURCE_DATABASE_URL STAMP_TARGET_DATABASE_URL
  STAMP_SOURCE_DATABASE_URL="$(fixture_dsn "$stamp_source")"
  STAMP_TARGET_DATABASE_URL="$(fixture_dsn "$stamp_target")"
  psql -Xq "$dsn" -v ON_ERROR_STOP=1 -c "CREATE DATABASE $stamp_source" -c "CREATE DATABASE $stamp_target"
  for endpoint in "$STAMP_SOURCE_DATABASE_URL" "$STAMP_TARGET_DATABASE_URL"; do
    for file in db/migrations/*.sql db/seeds/*.sql; do
      psql -Xq "$endpoint" -v ON_ERROR_STOP=1 -f "$file"
    done
  done
  psql -Xq "$STAMP_SOURCE_DATABASE_URL" -v ON_ERROR_STOP=1 -f db/tests/stamp_cutover_cross_database.sql
  if [[ "${2:-}" == --with-tls ]]; then
    for endpoint in "$STAMP_SOURCE_DATABASE_URL" "$STAMP_TARGET_DATABASE_URL"; do
      psql -Xq "$endpoint" -v ON_ERROR_STOP=1 -v runtime_role=staffmatch_runtime -f db/grants/production_runtime.sql
      psql -Xq "$endpoint" -v ON_ERROR_STOP=1 -f db/tests/stamp_cutover_api_fixture.sql
    done
  else
    stamp_cleanup
  fi
}

stamp_cleanup() {
  psql -Xq "$dsn" -v ON_ERROR_STOP=1 -c "DROP DATABASE $stamp_source" -c "DROP DATABASE $stamp_target" \
    -c 'DROP ROLE staffmatch_cutover_data_fixture, staffmatch_cutover_orchestrator_fixture'
}

case "${1:-}" in
  audit-cutover) audit_cutover ;;
  stamp-cutover) stamp_cutover "${2:-}" "${3:-}" ;;
  stamp-cleanup) stamp_cleanup ;;
  *) echo "Usage: $0 {audit-cutover|stamp-cutover ORACLE [--with-tls]|stamp-replication ORACLE|stamp-cleanup}" >&2; exit 2 ;;
esac
