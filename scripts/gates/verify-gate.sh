#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export PATH="$HOME/.elan/bin:$PATH"

GATE="${1:-all}"

run_g0() {
  echo "=================================================================="
  echo "[Gate G0] Formal Lean 4 Proofs (0 sorry), Axiom Audit & Oracle Sync"
  echo "=================================================================="
  cd "$ROOT_DIR/formal"
  lake build
  if grep -rn "sorry" StaffMatchingSpec/ >/dev/null 2>&1; then
    echo "[FAIL] Found 'sorry' in Lean 4 proof files!"
    exit 1
  fi
  if grep -rn "axiom " StaffMatchingSpec/ >/dev/null 2>&1; then
    echo "[FAIL] Found custom 'axiom' in Lean 4 proof files!"
    exit 1
  fi
  AXIOM_OUT="$(lake env lean AxiomCheck.lean)"
  echo "$AXIOM_OUT"
  if echo "$AXIOM_OUT" | grep -q "sorryAx"; then
    echo "[FAIL] Lean 4 theorem depends on sorryAx!"
    exit 1
  fi
  if ! lake env lean --run OracleGen.lean -- --stdout | cmp ../contracts/lean-oracle-vectors.json -; then
    echo "[FAIL] Lean oracle vectors are out of sync. Regenerate with lake env lean --run OracleGen.lean." >&2
    return 1
  fi
  cd "$ROOT_DIR"
  test -f contracts/openapi.yaml
  test -f contracts/plugin-abi.wit
  test -f contracts/invariants.json
  test -f contracts/lean-oracle-vectors.json
  node -e '
    const fs = require("fs");
    const oracle = JSON.parse(fs.readFileSync("contracts/lean-oracle-vectors.json", "utf8"));
    const inv = JSON.parse(fs.readFileSync("contracts/invariants.json", "utf8"));
    const mappedTheorems = new Set(inv.invariants.flatMap(i => [i.lean_theorem, ...(i.sub_theorems || [])]));
    for (const thm of oracle.theorems_verified) {
      if (!mappedTheorems.has(thm)) {
        console.error(`[FAIL] Missing Lean 4 theorem in contracts/invariants.json: ${thm}`);
        process.exit(1);
      }
    }
    console.log(`[OK] All ${oracle.theorems_verified.length} Lean 4 theorems are mapped in contracts/invariants.json`);
  '
  echo "[PASS] Gate G0 passed (Lean 4 theorems verified, 0 sorry, dynamic OracleGen sync verified)."
}

run_g0_publication_model() {
  local checker="${APALACHE_MC:-apalache-mc}"
  if ! command -v "$checker" >/dev/null 2>&1; then
    echo "[NOT VERIFIED] G0-2 requires Apalache (apalache-mc or APALACHE_MC)." >&2
    return 1
  fi
  "$checker" check --init=Init --next=Next --length=12 --discard-disabled=false --no-deadlock=false \
    --inv=TypeOK,PublicationSafe,VisibleIsCurrent,HasNext \
    --out-dir="$ROOT_DIR/target/apalache" "$ROOT_DIR/spec/tla/DurableMatchingWorkflow.tla"
}

run_g0_oracle_scale() {
  if ! command -v uv >/dev/null 2>&1; then
    echo "[NOT VERIFIED] G0-3 requires uv for JSON Schema validation." >&2
    return 1
  fi
  uv run --no-project "$ROOT_DIR/scripts/gates/verify-g0-3.py"
}

run_g1() {
  echo "=================================================================="
  echo "[Gate G1] Bicep IaC, Governance Tags & Empirical PostgreSQL RLS/PII"
  echo "=================================================================="
  cd "$ROOT_DIR"
  az bicep build --file infra/main.bicep --stdout > /dev/null
  az bicep build --file infra/stacks/tenant-shared-rls.bicep --stdout > /dev/null
  az bicep build --file infra/stacks/tenant-stamp.bicep --stdout > /dev/null

  for bf in infra/main.bicep infra/modules/*.bicep infra/stacks/*.bicep; do
    if ! grep -q "SecurityControl" "$bf" || ! grep -q "CostControl" "$bf"; then
      echo "[FAIL] Missing SecurityControl=Ignore or CostControl=Ignore tag enforcement in $bf"
      exit 1
    fi
  done

  FORCE_RLS_COUNT=$(grep -h "FORCE ROW LEVEL SECURITY" db/migrations/*.sql | wc -l | tr -d ' ')
  if [ "$FORCE_RLS_COUNT" -lt 25 ]; then
    echo "[FAIL] Expected at least 25 FORCE ROW LEVEL SECURITY declarations across public + 5 schemas, found $FORCE_RLS_COUNT"
    exit 1
  fi

  # Verify HorizonDB 5-Schema Architecture & Pipelines DDL
  for schema in saas_control industry_master pii_vault matching_core contract_finance; do
    grep -q "CREATE SCHEMA IF NOT EXISTS $schema" db/migrations/006_horizon_5schemas_and_pipelines.sql
  done
  grep -q "v_published_job_order_ai" db/migrations/006_horizon_5schemas_and_pipelines.sql
  grep -q "v_published_staff_ai" db/migrations/006_horizon_5schemas_and_pipelines.sql
  grep -q "matching_core.fetch_eligible_candidate_edges" db/migrations/006_horizon_5schemas_and_pipelines.sql
  grep -q "pii_vault.reveal_staff_contact" db/migrations/006_horizon_5schemas_and_pipelines.sql
  grep -q "matching_core.durable_workflow_instances" db/migrations/006_horizon_5schemas_and_pipelines.sql

  # Execute empirical PostgreSQL RLS coverage & Pool/PII behavioral tests
  if [ -n "${TEST_DATABASE_URL:-}" ]; then
    echo "Running empirical SQL test suites against TEST_DATABASE_URL..."
    for f in db/migrations/*.sql db/seeds/*.sql; do
      psql "$TEST_DATABASE_URL" -v ON_ERROR_STOP=1 -q -f "$f"
    done
    psql "$TEST_DATABASE_URL" -v ON_ERROR_STOP=1 -f db/tests/rls_coverage_test.sql
    psql "$TEST_DATABASE_URL" -v ON_ERROR_STOP=1 -f db/tests/pool_and_pii_behavior_test.sql
  elif command -v psql >/dev/null 2>&1 && psql -d postgres -c "SELECT 1" >/dev/null 2>&1; then
    EPHEMERAL_DB="staffmatch_gate_verify_$$"
    echo "Running empirical SQL test suites against local PostgreSQL ($EPHEMERAL_DB)..."
    trap 'psql -d postgres -q -c "DROP DATABASE IF EXISTS $EPHEMERAL_DB;" >/dev/null 2>&1 || true' EXIT
    psql -d postgres -v ON_ERROR_STOP=1 -q -c "CREATE DATABASE $EPHEMERAL_DB;"
    for f in db/migrations/*.sql db/seeds/*.sql; do
      psql -d "$EPHEMERAL_DB" -v ON_ERROR_STOP=1 -q -f "$f"
    done
    psql -d "$EPHEMERAL_DB" -v ON_ERROR_STOP=1 -f db/tests/rls_coverage_test.sql
    psql -d "$EPHEMERAL_DB" -v ON_ERROR_STOP=1 -f db/tests/pool_and_pii_behavior_test.sql
    psql -d postgres -v ON_ERROR_STOP=1 -q -c "DROP DATABASE IF EXISTS $EPHEMERAL_DB;"
    trap - EXIT
  else
    echo "[FAIL] G1 requires a disposable PostgreSQL database for the live SQL suites." >&2
    return 1
  fi

  echo "[PASS] Gate G1 passed (Bicep 0 warnings, SecurityControl/CostControl=Ignore enforced, $FORCE_RLS_COUNT FORCE RLS tables, empirical SQL suites passed)."
}

run_g2() {
  echo "=================================================================="
  echo "[Gate G2 local checks] Rust Lint/Format, Security Guard, Lean PII Oracle & Proptest"
  echo "=================================================================="
  cd "$ROOT_DIR"
  cargo fmt --all -- --check
  cargo clippy --workspace --all-targets -- -D warnings
  cargo test -p staff-matching-security-guard -- --nocapture
  echo "[PASS] Local G2 checks only; run rust-coverage.sh and rust-mutations.sh security for G2-3."
}

run_g3() {
  echo "=================================================================="
  echo "[Gate G3 local checks] MCMF correctness, Learning & Wasm Clamp"
  echo "=================================================================="
  cd "$ROOT_DIR"
  cargo test --locked -p staff-matching-solver -p staff-matching-feedback-learning -p staff-matching-wasm-plugins -p staff-matching-wasm-plugin-host -- --nocapture
  echo "[PASS] Local G3 checks only; use G3-4 <benchmark.json> for target-worker evidence."
}

run_g3_scale() {
  local artifact="${1:-}"
  if [ ! -f "$artifact" ]; then
    echo "[NOT VERIFIED] G3-4 requires a benchmark JSON artifact from the target 8 vCPU worker." >&2
    return 1
  fi

  local commit p95
  commit="$(git -C "$ROOT_DIR" rev-parse HEAD)"
  p95="$(jq -ers --arg commit "$commit" '
    if length != 1 then error("G3-4 requires exactly one benchmark report") else .[0] end
    | if .commit != $commit then error("G3-4 benchmark commit does not match HEAD")
      elif .logical_cpus != 8 or .rayon_threads != 8 then error("G3-4 requires an 8 vCPU worker and 8 Rayon threads")
      elif .profile != "release" or .database != false or .plugins != false
        or .staff != 10000 or .jobs != 1000 then error("G3-4 requires the release solver-only scale workload")
      else .workloads.connected_exact_kernel end
    | if (.outcome | .components == 1 and .eligible_edges == 25000 and .retained_edges == .eligible_edges
        and .assigned_pairs == 2000 and .total_utility_bp == 19999000 and .expected_utility_bp == .total_utility_bp
        and .optimality_scope == "all_eligible_candidates") | not
      then error("G3-4 requires the unpruned connected workload with the exact optimum") else . end
    | if (.samples_us | type != "array" or length < 30
        or any(.[]; type != "number" or (isfinite | not) or . <= 0 or . != floor))
      then error("G3-4 requires at least 30 positive integer samples in microseconds") else . end
    | (.samples_us | sort | .[((length * 95 / 100) | ceil) - 1]) as $p95
    | if .p95_us != $p95 then error("G3-4 reported p95 disagrees with raw samples")
      elif $p95 >= 1800000 then error("G3-4 p95 \($p95) us must be less than 1800000 us")
      else $p95 end
  ' "$artifact")"
  echo "[PASS] G3-4 benchmark evidence for $commit: p95 ${p95} us, 8 logical CPUs reported."
}

run_g4() {
  echo "=================================================================="
  echo "[Gate G4] Headless BFF API & Multi-Device Responsive Web Portal"
  echo "=================================================================="
  cd "$ROOT_DIR"
  cargo test -p staff-matching-api-bff -- --nocapture
  node apps/web-portal/verify-ui-contract.mjs
  echo "[PASS] Local G4 API and UI contract checks; use G4-2 for real-browser checks."
}

run_g4_browser() {
  cd "$ROOT_DIR"
  npm --prefix apps/web-portal run test:e2e
  echo "[PASS] G4-2 real-browser checks against the isolated demo BFF."
}

run_g5_local() {
  echo "=================================================================="
  echo "[G5 local checks] Fabric configuration and demo scenarios"
  echo "=================================================================="
  cd "$ROOT_DIR"
  node fabric/verify-fabric-governance.mjs
}

run_g5() {
  echo "[NOT VERIFIED] G5 requires live OneLake PII scans, Fabric/Copilot cohort and isolation tests, and measured causal-analysis evaluation. Use G5-local for static checks only." >&2
  return 1
}

run_production_smoke() {
  local url="${SERVICE_API_BFF_URI:?Set SERVICE_API_BFF_URI to the production API base URL}"
  local token="${BFF_SMOKE_TOKEN:?Set BFF_SMOKE_TOKEN to a signed test-tenant operator token}"
  local tenant="${BFF_SMOKE_TENANT_ID:?Set BFF_SMOKE_TENANT_ID to the approved fixture tenant UUID}"
  local job="${BFF_SMOKE_JOB_ID:?Set BFF_SMOKE_JOB_ID to the approved fixture job UUID}"
  local uuid='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  url="${url%/}"
  if [[ "$url" != https://* ]]; then
    echo "[FAIL] The production smoke check requires HTTPS." >&2
    return 1
  fi
  if [[ ! "$tenant" =~ $uuid || ! "$job" =~ $uuid ]]; then
    echo "[FAIL] BFF_SMOKE_TENANT_ID and BFF_SMOKE_JOB_ID must be canonical lowercase UUIDs." >&2
    return 1
  fi

  local -a request=(curl -q -sS --proto '=https' --connect-timeout 5 --max-time 30)
  local -a json_response=(-f -w '\n%{http_code}\n')
  local job_url="$url/api/v1/jobs/$job?tenant_id=$tenant"
  local unauthenticated_status
  if ! "${request[@]}" "${json_response[@]}" "$url/api/v1/readyz" | jq -es '
    length == 2 and .[1] == 200 and (.[0] |
      .ready == true and .execution_mode == "production" and .db_connected == true
      and .schemas_verified == true and .demo_fallback_active == false)' >/dev/null; then
    echo "[FAIL] Production readiness did not confirm a live database without demo fallback." >&2
    return 1
  fi
  if ! unauthenticated_status="$("${request[@]}" -o /dev/null -w '%{http_code}' "$job_url")" ||
    [[ "$unauthenticated_status" != 401 ]]; then
    echo "[FAIL] Unauthenticated fixture job access did not return HTTP 401." >&2
    return 1
  fi
  if ! "${request[@]}" "${json_response[@]}" --header @- "$job_url" <<< "Authorization: Bearer $token" |
    jq -es --arg tenant "$tenant" --arg job "$job" '
      length == 2 and .[1] == 200 and (.[0].job | .tenant_id == $tenant and .job_id == $job)' >/dev/null; then
    echo "[FAIL] Authenticated job response did not match the configured fixture tenant and job." >&2
    return 1
  fi
  if ! "${request[@]}" "${json_response[@]}" --header @- -H 'Content-Type: application/json' \
    --data-binary "{\"tenant_id\":\"$tenant\",\"delta_job_id\":\"$job\"}" \
    "$url/api/v1/matching/global-mcmf" <<< "Authorization: Bearer $token" |
    jq -es --arg tenant "$tenant" --arg job "$job" --arg uuid "$uuid" '
      length == 2 and .[1] == 200 and (.[0] | .tenant_id == $tenant and (.result |
        .tenant_id == $tenant and .optimality_scope == "all_eligible_candidates" and
        (.assignments | type == "array" and any(.[]; .job_id == $job and (.staff_id | type == "string" and test($uuid))))))' >/dev/null; then
    echo "[FAIL] Allocation did not assign the configured fixture job within the configured tenant." >&2
    return 1
  fi
  echo "[PASS] Production smoke check only; this does not certify G6."
}

run_g6() {
  echo "[NOT VERIFIED] G6 requires separate evidence for load/SLO, live Stamp migration, PITR, Azure resources and coverage." >&2
  return 1
}

case "$GATE" in
  G0|g0) run_g0 ;;
  G0-2|g0-2) run_g0_publication_model ;;
  G0-3|g0-3) run_g0_oracle_scale ;;
  G1|g1) run_g1 ;;
  G2|g2) run_g2 ;;
  G3|g3) run_g3 ;;
  G3-4|g3-4) run_g3_scale "${2:-}" ;;
  G4|g4) run_g4 ;;
  G4-2|g4-2) run_g4_browser ;;
  G5|g5) run_g5 ;;
  G5-local|g5-local) run_g5_local ;;
  G6|g6) run_g6 ;;
  production-smoke) run_production_smoke ;;
  all|ALL)
    run_g0
    run_g1
    run_g2
    run_g3
    run_g4
    run_g5_local
    status=0
    run_g5 || status=1
    run_g6 || status=1
    exit "$status"
    ;;
  *)
    echo "Usage: $0 {G0|G0-2|G0-3|G1|G2|G3|G3-4 <benchmark.json>|G4|G4-2|G5-local|G5|G6|production-smoke|all}"
    exit 1
    ;;
esac
