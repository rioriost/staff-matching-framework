#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = ["jsonschema>=4.23,<5"]
# ///
"""Verify the local G0-3 artifact: uv run --no-project scripts/gates/verify-g0-3.py."""

import json
import shutil
import subprocess
import time
from collections import Counter, defaultdict
from pathlib import Path

from jsonschema import Draft202012Validator

ROOT = Path(__file__).resolve().parents[2]
LAKE = shutil.which("lake") or str(Path.home() / ".elan" / "bin" / "lake")
COUNT = 10_000
LIMIT_SECONDS = 5
OUTCOMES = {
    "pii_reveal": ("pii_reveal_ok", {True, False}),
    "pii_quota": ("remaining_15m_quota", {None, 0, 14}),
    "labor_feasibility": ("feasible", {True, False}),
    "normalized_feedback": ("score_direction", {"lower", "equal", "higher"}),
    "wasm_clamp": ("clamped_bp", {-1500, 0, 1500}),
}


def require(condition, message):
    if not condition:
        raise SystemExit(f"[FAIL] {message}")


def lake(*args, **kwargs):
    return subprocess.run([LAKE, *args], cwd=ROOT / "formal", **kwargs)


def timed_generation():
    start = time.perf_counter()
    try:
        result = lake(
            "exe", "oracle-gen", "--count", str(COUNT),
            check=True, stdout=subprocess.PIPE, timeout=LIMIT_SECONDS,
        )
    except subprocess.TimeoutExpired:
        raise SystemExit(f"[FAIL] Generation exceeded {LIMIT_SECONDS}s after build") from None
    elapsed = time.perf_counter() - start
    require(elapsed <= LIMIT_SECONDS, f"Generation took {elapsed:.3f}s after build")
    return result.stdout, elapsed


def main():
    tracked = ROOT / "contracts" / "lean-oracle-vectors.json"
    baseline = tracked.read_bytes()
    schema = json.loads((ROOT / "contracts" / "lean-oracle-boundary-vectors.schema.json").read_text())
    Draft202012Validator.check_schema(schema)
    validator = Draft202012Validator(schema)
    lake("build", check=True)

    artifact, elapsed = timed_generation()
    repeat, repeat_elapsed = timed_generation()
    require(artifact == repeat, "Repeated generation changed the artifact bytes")
    parsed = json.loads(artifact)
    validator.validate(parsed)
    cases = parsed["cases"]
    require(len(cases) == COUNT, f"Expected {COUNT} cases, got {len(cases)}")

    inputs = set()
    counts = Counter()
    observed = defaultdict(set)
    for case in cases:
        domain = case["domain"]
        identity = (domain, json.dumps(case["input"], sort_keys=True))
        require(identity not in inputs, f"Duplicate model input: {identity}")
        inputs.add(identity)
        counts[domain] += 1
        observed[domain].add(case["expected"][OUTCOMES[domain][0]])
    for domain, (_, required) in OUTCOMES.items():
        require(required <= observed[domain], f"Missing boundary outcomes for {domain}")

    small = lake("exe", "oracle-gen", "--count", "7", check=True, stdout=subprocess.PIPE)
    require(json.loads(small.stdout)["cases"] == cases[:7], "Small count is not the requested prefix")
    for value in ("0", "invalid", "1000000"):
        rejected = lake("exe", "oracle-gen", "--count", value, capture_output=True)
        require(rejected.returncode != 0 and not rejected.stdout, f"Invalid count accepted: {value}")

    for command in (
        ("exe", "oracle-gen", "--stdout"),
        ("env", "lean", "--run", "OracleGen.lean", "--", "--stdout"),
    ):
        output = lake(*command, check=True, stdout=subprocess.PIPE)
        require(output.stdout == baseline, "Legacy --stdout changed the tracked fixture bytes")
    require(tracked.read_bytes() == baseline, "Tracked oracle fixture was modified")
    print(f"[PASS] G0-3: {COUNT:,} distinct schema-valid cases in {elapsed:.3f}s "
          f"({repeat_elapsed:.3f}s repeat); legacy fixture unchanged")
    print("Lean domains: " + ", ".join(f"{name}={counts[name]:,}" for name in OUTCOMES))


if __name__ == "__main__":
    main()
