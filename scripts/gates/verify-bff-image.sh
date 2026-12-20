#!/usr/bin/env bash
set -euo pipefail

fail() {
  printf '[FAIL] BFF container package: %s\n' "$1" >&2
  exit 1
}

[[ "$(id -u)" == 10001 && "$(id -g)" == 10001 ]] || fail 'The image must run as the application user.'
app=/app/staff-matching-api-bff
[[ -x "$app" ]] || fail 'The image must contain the runnable BFF.'
for asset in index.html app.js styles.css; do
  [[ -s "/app/apps/web-portal/dist/$asset" ]] || fail "Missing packaged web portal asset: $asset."
done

work="$(mktemp -d)"
server=
cleanup() {
  local status=$?
  if [[ -n "$server" ]] && kill -0 "$server" 2>/dev/null; then
    kill "$server"
    wait "$server" || :
  fi
  if [[ "$status" != 0 ]]; then
    for log in "$work/startup.log" "$work/server.log"; do
      if [[ -f "$log" ]]; then cat "$log" >&2; fi
    done
  fi
  rm -f -- "$work/startup.log" "$work/server.log"
  rmdir -- "$work"
}
trap cleanup EXIT

unset STAFFMATCH_EXECUTION_MODE BFF_AUTH_SECRET HORIZONDB_URL DATABASE_URL
status=0
timeout --kill-after=2 5 "$app" > "$work/startup.log" 2>&1 || status=$?
if [[ "$status" != 1 ]] || ! grep -Fq 'Production requires BFF_AUTH_SECRET' "$work/startup.log"; then
  fail 'Default startup did not reject the missing production secret.'
fi

secret="$(tr -d '-' < /proc/sys/kernel/random/uuid)"
BFF_AUTH_SECRET="$secret" PORT=8080 "$app" > "$work/server.log" 2>&1 &
server=$!
base=http://127.0.0.1:8080
health=
for (( attempt = 0; attempt < 30; attempt++ )); do
  kill -0 "$server" 2>/dev/null || fail 'The packaged server exited before becoming live.'
  if health="$(curl -fs --max-time 1 "$base/api/v1/health")"; then break; fi
  sleep 0.25
done
grep -Fq '"execution_mode":"production"' <<< "$health" || fail 'The packaged server did not become live in production mode.'

expect_status() {
  local path=$1 expected=$2 actual
  actual="$(curl -sS --max-time 3 -o /dev/null -w '%{http_code}' "$base$path")" \
    || fail "Request to $path could not complete."
  [[ "$actual" == "$expected" ]] || fail "Expected $path to return $expected, got $actual."
}
expect_status /api/v1/readyz 503
expect_status /api/v1/jobs 401
expect_status / 404
printf '[PASS] BFF image starts as non-root and enforces production defaults without a live database.\n'
