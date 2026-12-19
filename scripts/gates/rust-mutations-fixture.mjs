export function syntheticMutationEvidence(packageName, commit, { caught = 9, missed = 1, timeout = 0, unviable = 0 } = {}) {
  const phase = (name, process_status) => ({
    phase: name,
    process_status,
    duration: 0.5,
    argv: ["cargo", "test", ...(name === "Build" ? ["--no-run"] : []), "--verbose", `--package=${packageName}`, "--locked"],
  });
  const build = () => phase("Build", "Success");
  const test = (status = "Success") => phase("Test", status);
  const outcomes = [{
    scenario: "Baseline",
    summary: "Success",
    log_path: "log/baseline.log",
    diff_path: null,
    phase_results: [build(), test()],
  }];
  for (const [count, summary, phases] of [
    [caught, "CaughtMutant", () => [build(), test({ Failure: 101 })]],
    [missed, "MissedMutant", () => [build(), test()]],
    [timeout, "Timeout", () => [build(), test("Timeout")]],
    [unviable, "Unviable", () => [phase("Build", { Failure: 101 })]],
  ]) {
    for (let index = 0; index < count; index += 1) {
      const line = outcomes.length;
      const file = "fixtures/src/lib.rs";
      const functionName = `predicate_${line}`;
      outcomes.push({
        scenario: { Mutant: {
          name: `${file}:${line}:9: replace ${functionName} -> bool with false`,
          package: packageName,
          file,
          function: {
            function_name: functionName,
            return_type: "-> bool",
            span: { start: { line, column: 1 }, end: { line, column: 19 } },
          },
          span: { start: { line, column: 9 }, end: { line, column: 14 } },
          replacement: "false",
          genre: "FnValue",
        } },
        summary,
        log_path: `log/mutant-${line}.log`,
        diff_path: `diff/mutant-${line}.diff`,
        phase_results: phases(),
      });
    }
  }
  return { commit, outcomes: {
    outcomes,
    total_mutants: outcomes.length - 1,
    caught,
    missed,
    timeout,
    unviable,
    success: 0,
    start_time: "2026-01-01T00:00:00.123456789Z",
    end_time: "2026-01-01T00:01:00Z",
    cargo_mutants_version: "27.1.0",
  } };
}
