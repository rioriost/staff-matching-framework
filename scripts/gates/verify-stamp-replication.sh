#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
oracle="$(cat "${1:?Pass the generated Stamp publication oracle}")"
if [[ "$(initdb --version)" != *" 17."* ]]; then
  echo '[FAIL] Stamp replication rehearsal requires PostgreSQL 17 server tools.' >&2
  exit 1
fi

base="$(mktemp -d /tmp/staffmatch-repl.XXXXXX)"
cleanup() {
  local result=$? stamp
  for stamp in source target; do
    if [[ -f "$base/$stamp/db/postmaster.pid" ]] &&
        ! pg_ctl -D "$base/$stamp/db" -m fast -w stop >/dev/null; then
      echo "[FAIL] Could not stop the $stamp fixture; keeping $base." >&2
      result=1
    fi
    if (( result != 0 )) && [[ -f "$base/$stamp/server.log" ]]; then
      tail -n 20 "$base/$stamp/server.log" >&2
    fi
  done
  if [[ ! -f "$base/source/db/postmaster.pid" && ! -f "$base/target/db/postmaster.pid" ]]; then
    rm -r -- "$base"
  fi
  return "$result"
}
trap cleanup EXIT

tenant=11111111-1111-1111-1111-111111111111
neighbor=22222222-2222-2222-2222-222222222222
source_id=fdd00000-0000-0000-0000-000000000001
target_id=fdd00000-0000-0000-0000-000000000002
transfer=fdd10000-0000-0000-0000-000000000001
legacy_transfer=fdd10000-0000-0000-0000-000000000002
source="postgresql:///postgres?host=$base/source/socket&port=5432&user=postgres"
target="postgresql:///postgres?host=$base/target/socket&port=5432&user=postgres"
source_conn="host=$base/source/socket port=5432 dbname=postgres user=postgres"

sql() {
  psql -XqAt -v ON_ERROR_STOP=1 -v "tenant=$tenant" -v "neighbor=$neighbor" \
    -v "source_id=$source_id" -v "target_id=$target_id" -v "transfer=$transfer" \
    -v "legacy_transfer=$legacy_transfer" -v "oracle=$oracle" "$@"
}

wait_for_result() {
  local dsn="$1" label="$2" query="$3" start=$SECONDS answer
  while (( SECONDS - start < 45 )); do
    answer="$(sql "$dsn" -c "$query")" || return 1
    if [[ "$answer" == t ]]; then return 0; fi
    sleep 0.2
  done
  printf '[FAIL] Timed out waiting for %s.\n' "$label" >&2
  return 1
}

for stamp in source target; do
  root="$base/$stamp"
  mkdir -p "$root/socket"
  initdb -D "$root/db" -U postgres --auth-local=trust --auth-host=reject --no-locale -E UTF8 > "$root/init.log"
  pg_ctl -D "$root/db" -l "$root/server.log" \
    -o "-c listen_addresses='' -p 5432 -k $root/socket -c wal_receiver_status_interval=1" -w start >/dev/null
  if [[ "$stamp" == source ]]; then
    dsn="$source" authority="$source_id" dedicated=false
  else
    dsn="$target" authority="$target_id" dedicated=true
  fi
  for migration in db/migrations/*.sql; do
    sql "$dsn" -f "$migration" > "$root/migration.log" 2>&1 ||
      { cat "$root/migration.log" >&2; exit 1; }
  done
  sql "$dsn" -v "authority=$authority" -v "dedicated=$dedicated" <<'SQL'
INSERT INTO saas_control.tenants
    (tenant_id, tenant_slug, company_legal_name, dispatch_license_no, license_valid_until, plan_tier, status)
SELECT id, id::text, 'Synthetic tenant', 'Fixture', DATE '2099-01-01', 'standard', 'active'
FROM (VALUES (:'tenant'::uuid), (:'neighbor'::uuid)) AS tenants(id);
INSERT INTO saas_control.tenant_placements (tenant_id, isolation_mode, horizondb_writer_host,
    horizondb_reader_host, horizondb_database_name, blob_account_url, blob_container_prefix,
    servicebus_namespace, keyvault_key_uri, entra_uami_client_id)
SELECT id, CASE WHEN :'dedicated'::boolean AND id = :'tenant'::uuid THEN 'deployment_stamp' ELSE 'shared_rls' END,
    'fixture.invalid', 'fixture.invalid', 'fixture', 'https://fixture.invalid', 'fixture',
    'fixture', 'https://fixture.invalid/fixture', id
FROM (VALUES (:'tenant'::uuid), (:'neighbor'::uuid)) AS tenants(id);
INSERT INTO public.saas_tenants (tenant_id, tenant_slug, tenant_name, isolation_mode,
    deployment_stack, storage_container, key_vault_key_uri)
SELECT id, id::text, 'Synthetic tenant', 'SharedPoolRls', 'fixture', 'fixture', 'https://fixture.invalid/fixture'
FROM (VALUES (:'tenant'::uuid), (:'neighbor'::uuid)) AS tenants(id);
INSERT INTO saas_control.stamp_cutover_authority (authority_id, dedicated_tenant_id)
VALUES (:'authority', CASE WHEN :'dedicated'::boolean THEN :'tenant'::uuid END);
DO $$
BEGIN
    IF has_function_privilege('staffmatch_fenced_runtime',
        'saas_control.prepare_stamp_publication(uuid)', 'EXECUTE') THEN
        RAISE EXCEPTION 'Application runtime must not create publications';
    END IF;
END;
$$;
SELECT saas_control.prepare_stamp_cutover(:'transfer', :'tenant', :'source_id', :'target_id',
    1, 2, sha256(convert_to('synthetic fixture only', 'UTF8'))) \gset prepared_
SQL
done

assert_admission_oracle() {
  local label="$1" observed="$2" expected
  expected="$(sql "$source" -v "label=$label" <<'SQL'
SELECT (:'oracle'::jsonb -> 'admission' ->> :'label')::boolean;
SQL
)"
  if [[ "$expected" != "$observed" ]]; then
    printf '[FAIL] Publication case %s: Lean=%s, PostgreSQL=%s.\n' "$label" "$expected" "$observed" >&2
    return 1
  fi
}

reject_publication() {
  local dsn="$1" label="$2" requested="$3" expected="$4" prepare="${5:-}"
  if sql "$dsn" -v "requested=$requested" -v VERBOSITY=verbose > "$base/reject.log" 2>&1 <<SQL
BEGIN;
$prepare
SELECT saas_control.prepare_stamp_publication(:'requested');
ROLLBACK;
SQL
  then
    printf '[FAIL] Invalid publication was accepted: %s.\n' "$label" >&2
    return 1
  fi
  grep -F "55000: $expected" "$base/reject.log" >/dev/null || { cat "$base/reject.log" >&2; return 1; }
  assert_admission_oracle "$label" f
}

reject_publication "$source" nonlogical "$transfer" 'Stamp publication requires a logical-WAL writer'
sql "$source" -c "ALTER SYSTEM SET wal_level = 'logical'"
pg_ctl -D "$base/source/db" -m fast -w restart > "$base/restart.log"
sql "$target" -c "ALTER SYSTEM SET wal_level = 'logical'"
pg_ctl -D "$base/target/db" -m fast -w restart >> "$base/restart.log"
placement_error='Publication requires the current shared source placement'
plan_error='Publication requires a locally verified cutover prepared on the shared source'
reject_publication "$target" target "$transfer" "$placement_error"
reject_publication "$source" unknown "$legacy_transfer" "$placement_error"
reject_publication "$source" identity "$transfer" 'Stamp publication requires a logged table and an UPDATE/DELETE replica identity containing tenant_id'
sql "$source" -f db/grants/stamp_replication_identity.sql
sql "$source" -f db/grants/stamp_replication_identity.sql
reject_publication "$source" wrong_authority "$transfer" "$plan_error" \
  "UPDATE saas_control.stamp_cutover_authority SET authority_id = :'target_id';"
reject_publication "$source" dedicated_authority "$transfer" "$plan_error" \
  "UPDATE saas_control.stamp_cutover_authority SET dedicated_tenant_id = :'tenant';"
reject_publication "$source" legacy "$legacy_transfer" "$plan_error" "
  INSERT INTO saas_control.stamp_cutover_plans
    (transfer_id, tenant_id, source_authority, target_authority, source_generation,
     target_generation, initial_local_generation, receipt_key, phase, verify_local_copy)
  VALUES (:'legacy_transfer', :'neighbor', :'source_id', :'target_id', 1, 2, 1,
          sha256('synthetic fixture only'::bytea), 'source-ready', false);"

sql "$source" <<'SQL'
INSERT INTO public.staff_profiles (staff_id, tenant_id, display_code, masked_name, masked_phone,
    prefecture_code, municipality_code, nearest_station_code, job_category_code, hourly_wage_expectation)
SELECT id, tenant, label, 'S***', '***0', '13', '13101', 'test', 'fixture', 2000
FROM (VALUES ('fdd20000-0000-0000-0000-000000000001'::uuid, :'tenant'::uuid, 'update'),
             ('fdd20000-0000-0000-0000-000000000002'::uuid, :'tenant'::uuid, 'delete'),
             ('fdd20000-0000-0000-0000-000000000003'::uuid, :'neighbor'::uuid, 'never copy')) AS rows(id,tenant,label);
INSERT INTO public.pii_audit_ledger
    (entry_id, tenant_id, operator_id, operator_role, staff_id, action, prev_hash, entry_hash)
VALUES (1, :'tenant', 'fixture', 'Operator', :'tenant', 'fixture', 'fixture', 'fixture'),
       (2, :'neighbor', 'fixture', 'Operator', :'neighbor', 'fixture', 'fixture', 'fixture');
INSERT INTO pii_vault.pii_access_audit_ledger
    (audit_id, tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code)
VALUES (21, :'tenant', :'tenant', 'Operator', :'tenant', :'tenant', 'candidate_offer_call'),
       (22, :'tenant', :'tenant', 'Operator', :'tenant', :'tenant', 'candidate_offer_call'),
       (23, :'neighbor', :'neighbor', 'Operator', :'neighbor', :'neighbor', 'candidate_offer_call');
SQL
publication="$(sql "$source" <<'SQL'
SELECT saas_control.prepare_stamp_publication(:'transfer');
SQL
)"
test "$publication" = "staffmatch_stamp_${transfer//-/}"
assert_admission_oracle ready t
relation_count="$(sql "$source" -c 'SELECT count(*) FROM saas_control.stamp_copy_relations()')"
test "$relation_count" -gt 0
metadata="$(sql "$source" -v "publication=$publication" -v "relation_count=$relation_count" <<'SQL'
SELECT NOT p.puballtables AND p.pubinsert AND p.pubupdate AND p.pubdelete AND NOT p.pubtruncate
    AND (SELECT count(*) = :'relation_count'::integer
           AND bool_and(r.relation_oid IS NOT NULL AND
                        pt.rowfilter IS NOT DISTINCT FROM format('(tenant_id = %L::uuid)', :'tenant'))
         FROM pg_publication_tables pt
         LEFT JOIN saas_control.stamp_copy_relations() r ON (r.namespace, r.relation) = (pt.schemaname, pt.tablename)
         WHERE pt.pubname = p.pubname)
FROM pg_publication p WHERE p.pubname = :'publication';
SQL
)"
test "$metadata" = t

sql "$target" -v "source_conn=$source_conn" -v "publication=$publication" <<'SQL'
CREATE SUBSCRIPTION stamp_fixture CONNECTION :'source_conn' PUBLICATION :"publication" WITH (synchronous_commit = 'on');
SQL
wait_for_result "$target" 'all published tables and the filtered initial copy' "
  SELECT (SELECT count(*) = $relation_count AND bool_and(srsubstate = 'r') FROM pg_subscription_rel)
     AND (SELECT array_agg(display_code ORDER BY display_code) = ARRAY['delete', 'update'] FROM public.staff_profiles)"
sql "$source" <<'SQL'
UPDATE public.staff_profiles SET display_code = 'updated' WHERE tenant_id = :'tenant' AND display_code = 'update';
DELETE FROM public.staff_profiles WHERE tenant_id = :'tenant' AND display_code = 'delete';
UPDATE public.staff_profiles SET display_code = 'still excluded' WHERE tenant_id = :'neighbor';
INSERT INTO saas_control.tenant_user_roles (tenant_id, user_id, entra_object_id, role_code)
VALUES (:'tenant', :'tenant', :'tenant', 'tenant_operator'),
       (:'neighbor', :'neighbor', :'neighbor', 'tenant_operator');
SELECT saas_control.seal_stamp_source(:'transfer') \gset sealed_
SQL
wait_for_result "$target" 'selected changes and no unrelated tenant rows' "
  SELECT (SELECT array_agg(display_code) = ARRAY['updated'] FROM public.staff_profiles)
     AND (SELECT array_agg(tenant_id) = ARRAY['$tenant'::uuid] FROM saas_control.tenant_user_roles)
     AND (SELECT array_agg(entry_id) = ARRAY[1::bigint] FROM public.pii_audit_ledger)
     AND (SELECT array_agg(audit_id ORDER BY audit_id) = ARRAY[21::bigint, 22::bigint]
              AND bool_and(CASE chain_sequence
                    WHEN 1 THEN archive_hash_anchor = previous_hash
                    WHEN 2 THEN previous_chain_sequence = 1 AND previous_audit_id = 21
                    ELSE false END)
          FROM pii_vault.pii_access_audit_ledger)"
reject_publication "$source" fenced "$transfer" "$placement_error"

receipt="$(sql "$source" <<'SQL'
SELECT saas_control.export_stamp_fence_receipt(:'transfer');
SQL
)"
fence_lsn="$(sql "$source" -c 'SELECT pg_current_wal_flush_lsn()')"
wait_for_result "$source" 'the subscriber to acknowledge the durable source fence WAL boundary' "
  SELECT confirmed_flush_lsn >= '$fence_lsn'::pg_lsn
  FROM pg_replication_slots WHERE slot_name = 'stamp_fixture'"
manifest="$(sql "$source" <<'SQL'
SELECT saas_control.stamp_copy_manifest(:'transfer');
SQL
)"
test "$(sql "$target" <<'SQL'
SELECT (EXISTS (SELECT FROM public.staff_profiles WHERE tenant_id = :'tenant'))
         = (:'oracle'::jsonb #>> '{rows,planned}')::boolean
   AND (EXISTS (SELECT FROM public.staff_profiles WHERE tenant_id = :'neighbor'))
         = (:'oracle'::jsonb #>> '{rows,neighbor}')::boolean;
SQL
)" = t
sql "$target" -v "receipt=$receipt" -v "manifest=$manifest" <<'SQL'
SELECT saas_control.verify_stamp_target(:'transfer', :'receipt', :'manifest') \gset verified_
SQL
sql "$target" -c 'DROP SUBSCRIPTION stamp_fixture'
test "$(sql "$source" -c "SELECT count(*) FROM pg_replication_slots WHERE slot_name = 'stamp_fixture'")" = 0
sql "$source" -v "publication=$publication" <<'SQL'
DROP PUBLICATION :"publication";
SQL

reject_activation() {
  local label="$1" setup="$2" error="$3"
  if sql "$target" -v "receipt=$receipt" -v "manifest=$manifest" -v VERBOSITY=verbose \
      > "$base/reject.log" 2>&1 <<SQL
BEGIN;
$setup
SELECT saas_control.activate_stamp_target(:'transfer', :'receipt', :'manifest');
ROLLBACK;
SQL
  then
    printf '[FAIL] Invalid activation was accepted: %s.\n' "$label" >&2
    return 1
  fi
  grep -F "$error" "$base/reject.log" >/dev/null || { cat "$base/reject.log" >&2; return 1; }
  test "$(sql "$target" -v "label=$label" <<'SQL'
SELECT (:'oracle'::jsonb -> 'sequences' -> :'label') IS NOT DISTINCT FROM 'null'::jsonb;
SQL
)" = t
}

reject_activation exhausted "
  ALTER SEQUENCE public.pii_audit_ledger_entry_id_seq RESTART WITH 9223372036854775807;
  SELECT nextval('public.pii_audit_ledger_entry_id_seq') \\gset exhausted_" \
  '2200H: Stamp audit sequence exhausted:'
reject_activation incompatible 'ALTER SEQUENCE public.pii_audit_ledger_entry_id_seq INCREMENT BY 2;' \
  '55000: Incompatible Stamp audit sequence for'

sql "$target" -v "receipt=$receipt" -v "manifest=$manifest" <<'SQL'
SELECT setval('pii_vault.pii_access_audit_ledger_audit_id_seq', 4099, true) \gset checkpoint_
BEGIN;
SELECT saas_control.activate_stamp_target(:'transfer', :'receipt', :'manifest') \gset activation_
ROLLBACK;
SQL
test "$(sql "$target" <<'SQL'
SELECT (SELECT last_value = 1 AND NOT is_called FROM public.pii_audit_ledger_entry_id_seq)
   AND (SELECT last_value = 4099 AND is_called FROM pii_vault.pii_access_audit_ledger_audit_id_seq)
   AND (SELECT phase = 'target-staged' FROM saas_control.stamp_cutover_plans WHERE transfer_id = :'transfer');
SQL
)" = t
generation="$(sql "$target" -v "receipt=$receipt" -v "manifest=$manifest" <<'SQL'
SELECT saas_control.activate_stamp_target(:'transfer', :'receipt', :'manifest');
SQL
)"
test "$generation" = 2
test "$(sql "$target" <<'SQL'
WITH public_entry AS (
    INSERT INTO public.pii_audit_ledger
        (tenant_id, operator_id, operator_role, staff_id, action, prev_hash, entry_hash)
    VALUES (:'tenant', 'fixture', 'Operator', :'tenant', 'fixture', 'fixture', 'fixture')
    RETURNING entry_id
), vault_entry AS (
    INSERT INTO pii_vault.pii_access_audit_ledger
        (tenant_id, operator_id, operator_role, staff_id, proposal_id, purpose_code)
    VALUES (:'tenant', :'tenant', 'Operator', :'tenant', :'tenant', 'candidate_offer_call')
    RETURNING audit_id, chain_sequence, previous_audit_id, previous_chain_sequence
)
SELECT public_entry.entry_id = (:'oracle'::jsonb #>> '{sequences,public}')::bigint
   AND vault_entry.audit_id = (:'oracle'::jsonb #>> '{sequences,vault}')::bigint
   AND vault_entry.chain_sequence = 3 AND vault_entry.previous_audit_id = 22 AND vault_entry.previous_chain_sequence = 2
FROM public_entry, vault_entry;
SQL
)" = t
echo '[PASS] PG17 logical Stamp replication and audit sequence continuation match the Lean oracle.'
