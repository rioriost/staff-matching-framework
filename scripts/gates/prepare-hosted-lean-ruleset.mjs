import { prepareHostedLeanRuleset } from "./verify-hosted-lean.mjs";

try {
  const [repository, ...extra] = process.argv.slice(2);
  if (!repository || extra.length) {
    throw new Error("Usage: prepare-hosted-lean-ruleset.mjs OWNER/REPO");
  }
  const payload = prepareHostedLeanRuleset(repository);
  process.stdout.write(`${JSON.stringify(payload, null, 2)}\n`);
  console.error(`[DRAFT] Lean ruleset for ${repository}/main; no settings were changed.`);
} catch (error) {
  console.error(`[NOT VERIFIED] ${error.message}`);
  process.exitCode = 1;
}
