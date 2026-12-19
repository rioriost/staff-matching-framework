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

if ! command -v node >/dev/null; then
  echo "[FAIL] Rust mutation checks require Node.js." >&2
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

node scripts/gates/verify-rust-mutations.mjs "$report" "$package" "$commit" "$commit"
