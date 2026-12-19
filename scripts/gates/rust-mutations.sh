#!/usr/bin/env bash
set -euo pipefail

case "$#:${1:-}" in
  1:security) package=staff-matching-security-guard ;;
  1:solver) package=staff-matching-solver ;;
  *)
    echo "Usage: $0 {security|solver}" >&2
    exit 2
    ;;
esac

if ! command -v jq >/dev/null; then
  echo "[FAIL] Rust mutation checks require jq." >&2
  exit 1
fi
if ! version="$(cargo mutants --version)" || [ "$version" != "cargo-mutants 27.1.0" ]; then
  echo "[FAIL] Rust mutation checks require cargo-mutants 27.1.0." >&2
  exit 1
fi

cd "$(dirname "$0")/../.."
commit="$(git rev-parse HEAD)"
changes="$(git status --porcelain)"
mkdir -p target/staffmatch-mutations
output="$(mktemp -d "$PWD/target/staffmatch-mutations/$1.XXXXXX")"
report="$output/mutants.out/outcomes.json"
echo "Mutation report: $report"

status=0
cargo mutants --no-config -p "$package" --output "$output" --cargo-arg=--locked || status=$?
case "$status" in
  0|2|3) ;;
  *)
    echo "[FAIL] cargo-mutants did not complete (exit $status)." >&2
    exit "$status"
    ;;
esac

if [ -z "$changes" ] && [ "$(git rev-parse HEAD)" = "$commit" ] && [ -z "$(git status --porcelain)" ]; then
  printf '%s\n' "$commit" > "$output/commit"
else
  echo "[INFO] Worktree was not stable and clean; report is not commit evidence."
fi

jq -er --arg package "$package" '
  . as $report
  | (reduce .outcomes[1:][] as $outcome ({}; .[$outcome.summary] += 1)) as $counts
  | if .outcomes[0].scenario != "Baseline" or .outcomes[0].summary != "Success" then
      error("missing successful unmutated baseline")
    elif .total_mutants <= 0 or (.outcomes | length) != (.total_mutants + 1)
      or .total_mutants != (.caught + .missed + .timeout + .unviable)
      or [.caught, .missed, .timeout, .unviable] !=
        [($counts.CaughtMutant // 0), ($counts.MissedMutant // 0), ($counts.Timeout // 0), ($counts.Unviable // 0)]
      or any(.outcomes[1:][]; .scenario.Mutant.package != $package) then
      error("incomplete or inconsistent mutation results")
    else . end
  | (.caught + .missed + .timeout) as $viable
  | "\($package): \(.caught)/\($viable) caught, \(.missed) missed, \(.timeout) timed out, \(.unviable) unviable",
    (if $viable == 0 then error("no viable mutations")
     elif $report.timeout != 0 then error("resolve mutation timeouts before accepting the result")
     elif $report.caught * 100 < 90 * $viable then error("mutation score is below 90%")
     else "[PASS] Rust mutation score is at least 90%" end)
' "$report"
