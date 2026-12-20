import { prepareG6SigningPayload } from "./verify-g6-evidence.mjs";

try {
  const args = process.argv.slice(2);
  const policy = process.env.STAFFMATCH_G6_TRUST_POLICY;
  if (!policy || args.length !== 3 || args.some((arg) => !arg)) {
    throw new Error("Usage: STAFFMATCH_G6_TRUST_POLICY=/managed/trust.json node scripts/gates/prepare-g6-evidence.mjs OBSERVATIONS_JSON SOURCES_DIR ARTIFACT_FILE");
  }
  const payload = prepareG6SigningPayload(args[0], policy, args[1], args[2]);
  process.stdout.write(payload);
  console.error("[UNSIGNED] G6 signing payload prepared. No signature, Lean proof run, or release attestation was verified.");
} catch (error) {
  console.error(`[FAIL] ${error.message}`);
  process.exitCode = 1;
}
