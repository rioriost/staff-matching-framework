#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/gates/collect-g3-4.sh <full-commit-sha>

Run from a clean checkout of that exact commit on the trusted target 8 vCPU
worker. A passing report is saved to target/g3-4/<full-commit-sha>.json;
existing reports are never replaced. This does not authenticate the worker.

Exit codes: 0 report published, 1 not verified, 2 preflight failed.
EOF
}

preflight_fail() {
  printf '[PREFLIGHT FAILED] G3-4: %s\n' "$1" >&2
  exit 2
}

not_verified() {
  printf '[NOT VERIFIED] G3-4: %s No release report was published.\n' "$1" >&2
  exit 1
}

if [[ $# -eq 1 && $1 == --help ]]; then
  usage
  exit 0
fi
if [[ $# -ne 1 || ! $1 =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
  usage >&2
  preflight_fail 'Supply the full release commit SHA.'
fi
commit="$1"
CDPATH='' cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." \
  || preflight_fail 'Cannot enter the repository root.'

# Check this checkout and its actual commit, not an alternate Git view.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
export GIT_NO_REPLACE_OBJECTS=1

for tool in git cargo rustc node getconf; do
  command -v "$tool" >/dev/null || preflight_fail "Required tool not found: $tool."
done

checkout_problem() {
  local head entries changes
  head="$(git rev-parse --verify HEAD)" || { echo 'Cannot resolve checkout HEAD.'; return; }
  if [[ "$head" != "$commit" ]]; then
    printf 'Checkout HEAD (%s) does not match the requested commit (%s).\n' "$head" "$commit"
    return
  fi
  entries="$(git ls-files -v)" || { echo 'Cannot inspect Git index flags.'; return; }
  if grep -qE '^[a-zS] ' <<< "$entries"; then
    echo 'Use a full checkout without assume-unchanged or skip-worktree entries.'
    return
  fi
  changes="$(git -c core.fsmonitor=false status --porcelain=v1 --untracked-files=all --ignore-submodules=none)" \
    || { echo 'Cannot inspect checkout status.'; return; }
  if [[ -n "$changes" ]]; then
    echo 'Checkout is dirty (tracked, staged, or untracked changes).'
  fi
}

problem="$(checkout_problem)"
[[ -z "$problem" ]] || preflight_fail "$problem"

out_dir=target/g3-4
report="$out_dir/$commit.json"
[[ ! -e "$report" && ! -L "$report" ]] || preflight_fail "Report already exists: $report."

cpus="$(getconf _NPROCESSORS_ONLN)" || preflight_fail 'Cannot detect the online CPU count.'
[[ "$cpus" =~ ^[0-9]+$ ]] || preflight_fail 'Cannot detect the online CPU count.'
[[ "$cpus" == 8 ]] || not_verified "Run on the target 8 vCPU worker (detected $cpus online logical CPUs)."

rustc="$(type -P rustc)" || preflight_fail 'Cannot resolve the rustc executable.'
rustc_version="$("$rustc" --version)" || preflight_fail 'Cannot determine the compiler version.'
[[ -n "$rustc_version" ]] || preflight_fail 'Cannot determine the compiler version.'

umask 077
mkdir -p -- "$out_dir" || preflight_fail "Cannot create $out_dir."
staging="$(mktemp -d "$out_dir/.collect.XXXXXX")" || preflight_fail 'Cannot create the staging directory.'
draft="$staging/$commit.json"
trap 'rm -f -- "$draft" && rmdir -- "$staging" || true' EXIT
trap 'not_verified "Collection interrupted."' HUP INT TERM

if ! BENCHMARK_COMMIT="$commit" BENCHMARK_RUSTC="$rustc_version" RAYON_NUM_THREADS=8 \
  RUSTC="$rustc" RUSTC_WRAPPER='' RUSTC_WORKSPACE_WRAPPER='' \
  cargo run --locked --release -p staff-matching-api-bff --example allocation_benchmark -- 30 > "$draft"; then
  not_verified 'The benchmark command failed.'
fi
verdict="$(./scripts/gates/verify-gate.sh G3-4 "$draft")" || not_verified 'The release verifier rejected the report.'
problem="$(checkout_problem)"
[[ -z "$problem" ]] || not_verified "$problem"

# Linking into the same directory tree publishes the complete file without replacing a racing writer.
ln -- "$draft" "$out_dir/" || not_verified "Cannot publish $report."
printf '%s\nRelease report: %s/%s\n' "$verdict" "$PWD" "$report"
