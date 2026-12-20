#!/usr/bin/env bash
set -euo pipefail

case "$#:$*" in
  0:) ;;
  1:--with-tls)
    : "${STAFFMATCH_TEST_DB_URL:?set the restricted TLS URL for the current-schema fixture}"
    : "${STAFFMATCH_TEST_DB_MISSING_GRANT_URL:?set the missing-grant TLS URL for the current-schema fixture}"
    : "${STAFFMATCH_TEST_DB_VAULT_GRANT_URL:?set the vault-grant TLS URL for the current-schema fixture}"
    : "${STAFFMATCH_TEST_DB_ROUTING_GRANT_URL:?set the routing-grant TLS URL for the current-schema fixture}"
    : "${STAFFMATCH_TEST_DB_AI_SOURCE_GRANT_URL:?set the AI source-grant TLS URL for the current-schema fixture}"
    : "${STAFFMATCH_TEST_DB_AI_STAGING_GRANT_URL:?set the AI staging-grant TLS URL for the current-schema fixture}"
    : "${STAFFMATCH_TEST_DB_AI_EXECUTE_GRANT_URL:?set the AI approval-grant TLS URL for the current-schema fixture}"
    : "${STAFFMATCH_TEST_DB_PRE_011_URL:?set the restricted TLS URL for the pre-011 fixture}"
    : "${STAFFMATCH_RUNTIME_MEMBERSHIP_ORACLE_PATH:?set the generated Lean runtime-membership oracle path}"
    : "${STAFFMATCH_PRODUCTION_SEARCH_ORACLE_PATH:?set the generated Lean production-candidate-search oracle path}"
    : "${STAFFMATCH_STAMP_GENERATION_ORACLE_PATH:?set the generated Lean Stamp-generation oracle path}"
    : "${STAFFMATCH_STAMP_ROUTING_ORACLE_PATH:?set the generated Lean Stamp-routing oracle path}"
    : "${STAFFMATCH_AUDIT_CHAIN_ORACLE_PATH:?set the generated Lean audit-chain oracle path}"
    : "${STAFFMATCH_TEST_STAMP_SOURCE_URL:?set the restricted TLS URL for the cutover source fixture}"
    : "${STAFFMATCH_TEST_STAMP_TARGET_URL:?set the restricted TLS URL for the cutover destination fixture}"
    : "${HORIZONDB_CA_CERT:?set the TLS fixture CA certificate path}"
    set -- -- --include-ignored --test-threads=1
    if [ -z "${STAFFMATCH_SHARED_PII_ORACLE_PATH+x}" ]; then
      echo "[INFO] No shared Lean PII oracle supplied; skipping its separate differential test."
      set -- "$@" --skip tests::lean4_shared_pii_policy_and_quota_match
    fi
    ;;
  *)
    echo "Usage: $0 [--with-tls]" >&2
    exit 2
    ;;
esac

cd "$(dirname "$0")/../.."
report=target/staffmatch-rust-coverage.json
mkdir -p target
cargo +nightly-2026-12-19 llvm-cov --workspace --locked --branch --json --summary-only \
  --ignore-filename-regex '(^|/)crates/[^/]+/(tests|examples|benches)/' \
  --output-path "$report" "$@"

jq -er '
  def measure($label; $counts; $minimum):
    if ($counts.count // 0) <= 0 then error($label + ": no coverage records") else
      {label: $label, covered: $counts.covered, count: $counts.count, minimum: $minimum,
       pass: ($counts.covered * 100 >= $minimum * $counts.count)}
    end;
  def measure_crate($crate; $metric; $minimum):
    [.files[] | select(.filename | test("(^|/)crates/\($crate)/src/")) | .summary[$metric]]
    | measure("\($crate) \($metric)";
        {count: (map(.count) | add), covered: (map(.covered) | add)}; $minimum);
  .data[0]
  | [
      measure("Workspace Rust lines"; .totals.lines; 90),
      measure("Workspace Rust branches"; .totals.branches; 85),
      measure_crate("security-guard"; "lines"; 95),
      measure_crate("security-guard"; "branches"; 90),
      measure_crate("matching-solver"; "lines"; 92),
      measure_crate("matching-solver"; "branches"; 88),
      measure_crate("wasm-plugin-host"; "lines"; 90),
      measure_crate("api-bff"; "lines"; 88),
      measure_crate("api-bff"; "branches"; 82)
    ]
  | (.[] | "\(if .pass then "[PASS]" else "[FAIL]" end) \(.label): \(.covered)/\(.count) (minimum \(.minimum)%)"),
    (if all(.[]; .pass) then empty else error("Rust coverage thresholds not met") end)
' "$report"
