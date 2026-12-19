#!/usr/bin/env bash
set -euo pipefail

case "$#:$*" in
  0:) ;;
  1:--with-tls)
    : "${STAFFMATCH_TEST_DB_URL:?set the restricted TLS URL for the current-schema fixture}"
    : "${STAFFMATCH_TEST_DB_MISSING_GRANT_URL:?set the missing-grant TLS URL for the current-schema fixture}"
    : "${STAFFMATCH_TEST_DB_PRE_011_URL:?set the restricted TLS URL for the pre-011 fixture}"
    : "${HORIZONDB_CA_CERT:?set the TLS fixture CA certificate path}"
    set -- -- --include-ignored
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
  .data[0] as $data
  | ([$data.files[] | select(.filename | test("(^|/)crates/security-guard/src/")) | .summary.lines]
     | {count: (map(.count) | add), covered: (map(.covered) | add)}) as $security
  | [
      measure("Workspace Rust lines"; $data.totals.lines; 90),
      measure("Workspace Rust branches"; $data.totals.branches; 85),
      measure("Security guard lines"; $security; 95)
    ]
  | (.[] | "\(if .pass then "[PASS]" else "[FAIL]" end) \(.label): \(.covered)/\(.count) (minimum \(.minimum)%)"),
    (if all(.[]; .pass) then empty else error("Rust coverage thresholds not met") end)
' "$report"
