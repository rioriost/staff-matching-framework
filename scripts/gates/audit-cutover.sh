#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
dsn="${TEST_DATABASE_URL:?Set TEST_DATABASE_URL to the disposable PostgreSQL fixture URI}"
database=staffmatch_ci_pre_027
cutover_dsn="$(node -e '
  const url = new URL(process.argv[1]);
  if (!/^postgres(?:ql)?:$/.test(url.protocol) || url.searchParams.has("dbname")) {
    throw new Error("Use a PostgreSQL fixture URI with the database in its path");
  }
  if (url.pathname === `/${process.argv[2]}`) throw new Error("Use the main fixture, not the cutover database");
  url.pathname = `/${process.argv[2]}`;
  process.stdout.write(url.href);
' "$dsn" "$database")"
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
