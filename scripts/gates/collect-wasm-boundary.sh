#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: bash scripts/gates/collect-wasm-boundary.sh <full-commit-sha> [--diagnose-macos]

Use a clean Linux or macOS checkout and installed Rust 1.100.1,
nightly-2026-12-19, cargo-fuzz 0.13.2, and Node.js. Keep the reported
target/wasm-boundary-evidence subdirectory even if collection fails.
--diagnose-macos runs a short sanitizer control, saves only diagnostic logs
under target/wasm-boundary-diagnostic, and cannot produce G6 inputs.
EOF
}

preflight_fail() {
  printf '[PREFLIGHT FAILED] Wasm boundary: %s\n' "$1" >&2
  exit 2
}

record_macos_toolchain() {
  local developer_dir
  sw_vers || return
  developer_dir="$(xcode-select --print-path)" || return
  [[ -n "$developer_dir" ]] || { echo 'No active developer directory.' >&2; return 1; }
  printf 'Developer directory: %s\n' "$developer_dir"
  if [[ "$developer_dir" != */CommandLineTools ]]; then
    xcodebuild -version || return
  fi
  printf 'macOS SDK: '
  xcrun --sdk macosx --show-sdk-version || return
  xcrun --sdk macosx clang --version
}

if [[ $# -eq 1 && $1 == --help ]]; then
  usage
  exit 0
fi
if [[ $# -lt 1 || $# -gt 2 || ! $1 =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ || ( $# -eq 2 && $2 != --diagnose-macos ) ]]; then
  usage >&2
  preflight_fail 'Supply the full release commit SHA and, optionally, --diagnose-macos.'
fi
commit="$1"
CDPATH='' cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." \
  || preflight_fail 'Cannot enter the repository root.'

unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE
export GIT_NO_REPLACE_OBJECTS=1
for tool in git cargo rustc node uname; do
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
kernel="$(uname -srm)" || preflight_fail 'Cannot determine the platform.'
case "${kernel%% *}" in
  Linux) os=linux ;;
  Darwin) os=macos ;;
  *) preflight_fail "Unsupported platform: $kernel." ;;
esac

release=1.100.1
nightly='nightly-2026-12-19'
fuzz_version=0.13.2
iterations=1000000
rss_limit_mb=2048
purpose=qualification
label=evidence
if [[ ${2:-} == --diagnose-macos ]]; then
  [[ "$os" == macos ]] || preflight_fail '--diagnose-macos requires a native macOS worker.'
  purpose=diagnostic
  label=diagnostic
  iterations=2000
fi
out_dir="target/wasm-boundary-$label"
export RUSTUP_AUTO_INSTALL=0
rustc="$(type -P rustc)" || preflight_fail 'Cannot resolve the rustc executable.'
release_cargo="$(cargo +"$release" --version)" || preflight_fail "Rustup Cargo $release is required."
release_rustc="$("$rustc" +"$release" --version)" || preflight_fail "Rustup rustc $release is required."
[[ "$release_cargo" == "cargo $release "* && "$release_rustc" == "rustc $release "* ]] \
  || preflight_fail "Cargo and rustc must both be $release."
nightly_cargo="$(cargo +"$nightly" --version)" || preflight_fail "Rustup Cargo $nightly is required."
nightly_details="$("$rustc" +"$nightly" -vV)" || preflight_fail "Rustup rustc $nightly is required."
nightly_rustc="${nightly_details%%$'\n'*}"
[[ "$nightly_cargo" == cargo\ *-nightly\ * && "$nightly_rustc" == rustc\ *-nightly\ * ]] \
  || preflight_fail "Cargo and rustc must both use $nightly."
host="$(sed -n 's/^host: //p' <<< "$nightly_details")"
case "$os:$host" in
  linux:x86_64-*-linux-*|linux:aarch64-*-linux-*|macos:x86_64-apple-darwin|macos:aarch64-apple-darwin) ;;
  *) preflight_fail "Unsupported native Rust host: $host ($os)." ;;
esac
fuzz_tool="$(cargo +"$nightly" fuzz --version)" || preflight_fail "cargo-fuzz $fuzz_version is required."
[[ "$fuzz_tool" == "cargo-fuzz $fuzz_version" ]] || preflight_fail "cargo-fuzz must be $fuzz_version."
node_version="$(node --version)" || preflight_fail 'Cannot determine the Node.js version.'

umask 077
[[ ! -L target && ! -L "$out_dir" ]] || preflight_fail 'The output root must not be a symlink.'
mkdir -p -- "$out_dir" || preflight_fail "Cannot create $out_dir."
evidence="$(node - "$out_dir" "$os" "$commit" <<'NODE'
const {mkdirSync} = require("node:fs");
const {randomUUID} = require("node:crypto");
const [root, os, commit] = process.argv.slice(2);
const path = `${root}/${os}-${commit}-${randomUUID()}`;
mkdirSync(path, {mode: 0o700});
console.log(path);
NODE
)" || preflight_fail 'Cannot create a private evidence directory.'
printf 'Wasm boundary %s: %s/%s\n' "$label" "$PWD" "$evidence"
mkdir -- "$evidence/.corpus" "$evidence/.artifacts"
manifest="$evidence/manifest.txt"
printf '%s\n' \
  "purpose=$purpose" "commit=$commit" "os=$os" "uname=$kernel" "rust_host=$host" "node=$node_version" \
  "release_toolchain=$release" "release_cargo=$release_cargo" "release_rustc=$release_rustc" \
  "fuzz_toolchain=$nightly" "fuzz_cargo=$nightly_cargo" "fuzz_rustc=$nightly_rustc" "cargo_fuzz=$fuzz_tool" \
  "fuzz_driver=Cargo.lock-bundled-libfuzzer" "fuzz_rss_limit_mb=$rss_limit_mb" \
  "fuzz_iterations=$iterations" "fuzz_sanitizer=address" "ASAN_OPTIONS=detect_leaks=1" "LSAN_OPTIONS=" \
  > "$manifest"

if [[ "$os" == macos ]] &&
    ! record_macos_toolchain > "$evidence/macos-toolchain.log" 2>&1; then
  preflight_fail "Cannot identify the macOS toolchain; see $evidence/macos-toolchain.log."
fi

export CARGO_TERM_COLOR=never RUSTC="$rustc" RUSTC_WRAPPER='' RUSTC_WORKSPACE_WRAPPER=''
# cargo-fuzz appends inherited RUSTFLAGS after its instrumentation flags.
unset RUSTFLAGS CARGO_ENCODED_RUSTFLAGS CARGO_BUILD_TARGET
if [[ ${CUSTOM_LIBFUZZER_PATH+x} || ${CUSTOM_LIBFUZZER_STD_CXX+x} ]]; then
  printf '[NOTICE] Ignoring custom libFuzzer linkage; using the bundled driver.\n' >&2
fi
unset CUSTOM_LIBFUZZER_PATH CUSTOM_LIBFUZZER_STD_CXX
fuzz_dir=crates/wasm-plugin-host/fuzz
fuzz_target_dir=target/wasm-boundary-fuzz
fuzz_executable="$fuzz_target_dir/$host/release/host_boundary"
metadata_exit=0
build_exit=not_run
fuzz_exit=not_run
timing_exit=not_run
verify_exit=not_run

cargo +"$nightly" metadata --locked --format-version 1 --manifest-path "$fuzz_dir/Cargo.toml" \
  >/dev/null 2>"$evidence/metadata.stderr.log" || metadata_exit=$?
if [[ "$metadata_exit" == 0 ]]; then
  build_exit=0
  cargo +"$nightly" fuzz build --fuzz-dir "$fuzz_dir" --target "$host" --target-dir "$fuzz_target_dir" \
    --codegen-units 8 --sanitizer address host_boundary \
    > "$evidence/fuzz-build.log" 2>&1 || build_exit=$?
fi
if [[ "$build_exit" == 0 && (! -f "$fuzz_executable" || ! -x "$fuzz_executable") ]]; then
  printf 'Missing built executable: %s\n' "$fuzz_executable" >> "$evidence/fuzz-build.log"
  build_exit=1
elif [[ "$build_exit" == 0 ]]; then
  if [[ "$os" == macos ]]; then
    linkage="$evidence/macos-fuzz-linkage.log"
    if ! xcrun vtool -show-build "$fuzz_executable" > "$linkage" 2>&1 ||
        ! grep -Eq '^[[:blank:]]*sdk[[:blank:]]+[0-9]+(\.[0-9]+)*$' "$linkage"; then
      preflight_fail "Cannot identify the linked macOS SDK; see $linkage."
    fi
  fi
  fuzz_exit=0
  # cargo-fuzz run collapses failures to its own status; execute the native binary to retain the sanitizer's exit.
  ASAN_OPTIONS=detect_leaks=1 LSAN_OPTIONS='' \
    "$fuzz_executable" \
    -seed=1 "-runs=$iterations" -max_len=512 -timeout=10 -detect_leaks=1 "-rss_limit_mb=$rss_limit_mb" \
    "-artifact_prefix=$evidence/.artifacts/" "$evidence/.corpus" \
    > "$evidence/fuzz.log" 2>&1 || fuzz_exit=$?
fi

if [[ "$metadata_exit" == 0 && "$purpose" == qualification ]]; then
  timing_exit=0
  BENCHMARK_COMMIT="$commit" BENCHMARK_RUSTC="$release_rustc" \
    cargo +"$release" run --locked --release --quiet -p staff-matching-wasm-plugin-host \
    --example hook_timing -- 10000 > "$evidence/hook-timing.json" \
    2>"$evidence/hook-timing.stderr.log" || timing_exit=$?
fi

if [[ "$timing_exit" != not_run || "$fuzz_exit" != not_run ]]; then
  verify_exit=0
  node --input-type=module - "$evidence" "$commit" "$os" "$fuzz_exit" "$iterations" "$purpose" \
    > "$evidence/verification.log" 2>&1 <<'NODE' || verify_exit=$?
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { verifyWasmFuzz, verifyWasmFuzzLog } from "./scripts/gates/verify-wasm-fuzz.mjs";
import { verifyWasmTiming } from "./scripts/gates/verify-wasm-timing.mjs";

const [dir, commit, os, fuzzExit, iterations, purpose] = process.argv.slice(2);
const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });
const read = (name) => decoder.decode(readFileSync(join(dir, name)));
function check(name, verify) {
  try {
    verify();
  } catch (error) {
    console.error(`${name}: ${error.message}`);
    process.exitCode = 1;
  }
}

if (purpose === "diagnostic") {
  check("fuzz.log", () => verifyWasmFuzzLog(read("fuzz.log"), Number(iterations)));
} else {
  if (fuzzExit !== "not_run") {
    check("fuzz.json", () => {
      const report = { commit, os, exit_code: Number(fuzzExit), log: read("fuzz.log") };
      writeFileSync(join(dir, "fuzz.json"), `${JSON.stringify(report)}\n`, { flag: "wx" });
      verifyWasmFuzz(report, commit, os, Number(iterations));
    });
  }
  check("hook-timing.json", () => {
    verifyWasmTiming(JSON.parse(read("hook-timing.json")), commit, os);
  });
}
NODE
fi

printf '%s\n' \
  "metadata_exit_code=$metadata_exit" "fuzz_build_exit_code=$build_exit" "fuzz_exit_code=$fuzz_exit" \
  "timing_exit_code=$timing_exit" "verification_exit_code=$verify_exit" >> "$manifest"
problem="$(checkout_problem)"
if [[ -n "$problem" ]]; then
  printf 'checkout=failed\ncheckout_problem=%s\n' "$problem" >> "$manifest"
  printf '[NOT VERIFIED] Wasm boundary: %s\n' "$problem" >&2
  exit 1
fi
printf 'checkout=clean\n' >> "$manifest"

if [[ "$metadata_exit" != 0 || "$build_exit" != 0 || "$fuzz_exit" != 0 || "$verify_exit" != 0 ||
      ( "$purpose" == qualification && "$timing_exit" != 0 ) ]]; then
  printf '[NOT VERIFIED] Wasm boundary: metadata=%s build=%s fuzz=%s timing=%s verification=%s. See %s.\n' \
    "$metadata_exit" "$build_exit" "$fuzz_exit" "$timing_exit" "$verify_exit" "$manifest" >&2
  exit 1
fi
if [[ "$purpose" == diagnostic ]]; then
  printf '[DIAGNOSTIC ONLY] Native macOS sanitizer control completed; not G6 evidence.\n'
  exit 0
fi
printf '[VERIFIED] Native Wasm boundary evidence passed both verifiers.\n'
