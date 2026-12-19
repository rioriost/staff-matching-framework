import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../..", import.meta.url));
const formal = fileURLToPath(new URL("../../formal", import.meta.url));
const roots = [
  {
    file: "infra/main.bicep",
    deployments: ["monitoring-sentinel", "keyvault-security", "storage", "horizondb", "container-apps"],
    group: true,
  },
  { file: "infra/stacks/tenant-shared-rls.bicep", sharedContainer: true, appliedTags: true },
  {
    file: "infra/stacks/tenant-stamp.bicep",
    deployments: ["[format('stamp-storage-{0}', parameters('tenantSlug'))]",
      "[format('stamp-hdb-{0}', parameters('tenantSlug'))]"],
    group: true,
    appliedTags: true,
  },
];

const deploymentType = "Microsoft.Resources/deployments@2025-04-01";
const groupType = "Microsoft.Resources/resourceGroups@2024-03-01";
const containerType = "Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01";
const tagCapable = new Set([
  groupType,
  "Microsoft.OperationalInsights/workspaces@2023-09-01",
  "Microsoft.Insights/components@2020-02-02",
  "Microsoft.Insights/workbooks@2023-06-01",
  "Microsoft.KeyVault/vaults@2023-07-01",
  "Microsoft.Storage/storageAccounts@2023-05-01",
  "Microsoft.HorizonDb/parameterGroups@2026-10-01-preview",
  "Microsoft.HorizonDb/clusters@2026-10-01-preview",
  "Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31",
  "Microsoft.ContainerRegistry/registries@2023-07-01",
  "Microsoft.App/managedEnvironments@2024-03-01",
  "Microsoft.App/containerApps@2024-03-01",
]);
const nonTagCapable = new Set([
  "Microsoft.Insights/diagnosticSettings@2021-05-01-preview",
  "Microsoft.Storage/storageAccounts/blobServices@2023-05-01",
  containerType,
  "Microsoft.HorizonDb/clusters/pools@2026-10-01-preview",
  "Microsoft.HorizonDb/clusters/authentications@2026-10-01-preview",
  "Microsoft.HorizonDb/clusters/pools/firewallRules@2026-10-01-preview",
  "Microsoft.Authorization/roleAssignments@2022-04-01",
]);
const controlKeys = {
  azureTags: ["SecurityControl", "CostControl"],
  containerMetadata: ["securityControl", "costControl"],
};
const knownControls = new Set(controlKeys.azureTags.map((key) => key.toLowerCase()));
const isObject = (value) => typeof value === "object" && value !== null && !Array.isArray(value);

function requireCheck(condition, at, message) {
  if (!condition) throw new Error(`${at}: ${message}`);
}

// This grammar is intentionally only for compiled tag/metadata object expressions.
function parseExpression(value, at) {
  requireCheck(typeof value === "string" && value.startsWith("[") && value.endsWith("]"),
    at, "expected a tag object or ARM tag expression");
  const body = value.slice(1, -1).trim();
  const token = /\s*(?:('(?:[^']|'')*')|([A-Za-z][A-Za-z0-9]*)|([(),]))/y;
  let match = token.exec(body);
  function take() {
    const next = match;
    match = token.exec(body);
    return next;
  }
  function punctuation(value) {
    requireCheck(match?.[3] === value, at, `expected ${value} in ARM tag expression`);
    take();
  }
  function term() {
    const next = take();
    if (next?.[1]) return next[1].slice(1, -1).replaceAll("''", "'");
    requireCheck(next?.[2], at, "unsupported ARM tag expression");
    punctuation("(");
    const args = [];
    if (match?.[3] !== ")") {
      args.push(term());
      while (match?.[3] === ",") {
        take();
        args.push(term());
      }
    }
    // Don't advance past the top-level closing token without preserving its end offset.
    requireCheck(match?.[3] === ")", at, "expected ) in ARM tag expression");
    const end = token.lastIndex;
    take();
    return { fn: next[2], args, end };
  }
  const parsed = term();
  requireCheck(parsed.end === body.length, at, "trailing or unsupported ARM tag expression syntax");
  return parsed;
}

function projectFields(entries, surface, at, armJsonValues) {
  const allowed = controlKeys[surface];
  const result = [];
  const seen = new Set();
  for (const [key, value] of entries) {
    if (!knownControls.has(key.toLowerCase())) continue;
    requireCheck(allowed.includes(key) && !seen.has(key), at, `unexpected control key casing or duplicate: ${key}`);
    requireCheck(typeof value === "string" && !/[\u0000-\u001f]/u.test(value) &&
      (!armJsonValues || !value.startsWith("[")), at, `non-literal control value: ${key}`);
    seen.add(key);
    result.push([key, value]);
  }
  return result;
}

function tagLayers(value, template, surface, at, callerAllowed) {
  function resolveValue(value, seen) {
    if (isObject(value)) return [projectFields(Object.entries(value), surface, at, true)];
    return resolveTerm(parseExpression(value, at), seen);
  }
  function resolveTerm({ fn, args } = {}, seen) {
    if (fn === "union" && args.length >= 2) {
      return args.flatMap((arg) => resolveTerm(arg, seen));
    }
    if (fn === "variables" && args.length === 1 && typeof args[0] === "string") {
      const [name] = args;
      const vars = template.variables;
      requireCheck(name !== "copy" && isObject(vars) && Object.hasOwn(vars, name) && !seen.has(name),
        at, `unknown, unsupported, or recursive ARM tag variable: ${name}`);
      return resolveValue(vars[name], new Set([...seen, name]));
    }
    if (fn === "parameters" && args.length === 1 && args[0] === "tags" && callerAllowed) {
      // A module must enforce the policy even if its input map contains conflicting controls.
      return [null];
    }
    if (fn === "createObject" && args.length % 2 === 0 && args.every((arg) => typeof arg === "string")) {
      const entries = [];
      for (let i = 0; i < args.length; i += 2) entries.push([args[i], args[i + 1]]);
      return [projectFields(entries, surface, at, false)];
    }
    throw new Error(`${at}: unsupported ARM tag object expression ${fn ?? "(literal)"}`);
  }
  return resolveValue(value, new Set());
}

function gatherChecks(template, rules, callerAllowed = false) {
  const { file, group, sharedContainer, appliedTags, deployments = [] } = rules;
  const expectedSchema = group ? "2018-05-01/subscriptionDeploymentTemplate" : "2019-04-01/deploymentTemplate";
  requireCheck(template.$schema === `https://schema.management.azure.com/schemas/${expectedSchema}.json#` &&
    !Object.hasOwn(template, "languageVersion") && Array.isArray(template.resources), file, "unsupported ARM template shape");
  const pending = new Set(deployments);
  const checks = [];
  let countTagged = 0;
  let countGroups = 0;
  for (const resource of template.resources) {
    const at = `${file} > ${resource.type} ${resource.name}`;
    requireCheck(typeof resource.name === "string" && !Object.hasOwn(resource, "resources") &&
      !Object.hasOwn(resource, "copy"), at, "unsupported ARM resource shape");
    const kind = `${resource.type}@${resource.apiVersion}`;
    if (kind === deploymentType) {
      requireCheck(pending.delete(resource.name), at, "unexpected nested deployment");
      const props = resource.properties;
      requireCheck(isObject(props?.template) && props.expressionEvaluationOptions?.scope === "inner" &&
        !Object.hasOwn(props, "templateLink") && !Object.hasOwn(props, "parametersLink") &&
        props.template.parameters?.tags?.type === "object" &&
        isObject(props.parameters?.tags) && Object.hasOwn(props.parameters.tags, "value"),
      at, "expected an inline inner-scope deployment with an object tag argument");
      checks.push({ at: `${at} (tags argument)`, surface: "azureTags",
        layers: tagLayers(props.parameters.tags.value, template, "azureTags", at, callerAllowed) });
      checks.push(...gatherChecks(props.template, { file: at }, true));
    } else if (tagCapable.has(kind)) {
      countTagged++;
      if (kind === groupType) countGroups++;
      checks.push({ at, surface: "azureTags",
        layers: tagLayers(resource.tags, template, "azureTags", at, callerAllowed) });
    } else {
      requireCheck(nonTagCapable.has(kind), at, `unclassified resource API ${kind}`);
      requireCheck(!Object.hasOwn(resource, "tags"), at, "unexpected tags on non-tag-capable resource");
      if (sharedContainer) {
        requireCheck(kind === containerType && template.resources.length === 1, at,
          "expected the standalone shared-tenant container");
        checks.push({ at, surface: "containerMetadata",
          layers: tagLayers(resource.properties?.metadata, template, "containerMetadata", at, callerAllowed) });
      }
    }
  }
  requireCheck(pending.size === 0, file, `missing nested deployments: ${[...pending].join(", ")}`);
  requireCheck(countGroups === (group ? 1 : 0), file, "unexpected number of resource groups");
  requireCheck(sharedContainer ? countTagged === 0 && checks.length === 1 : countTagged > 0,
    file, "missing the expected tag or shared-tenant metadata surface");
  if (appliedTags) {
    requireCheck(template.outputs?.appliedTags?.type === "object", file, "missing appliedTags output");
    checks.push({ at: `${file} > appliedTags output`, surface: "azureTags",
      layers: tagLayers(template.outputs.appliedTags.value, template, "azureTags", file, callerAllowed) });
  }
  return checks;
}

function run(command, args, options) {
  const result = spawnSync(command, args, { encoding: "utf8", maxBuffer: 8 * 1024 * 1024, ...options });
  if (result.error) throw result.error;
  return result;
}

function requireSuccess(result, at) {
  requireCheck(result.status === 0, at, `${result.signal ?? `exit ${result.status}`}\n${result.stdout}${result.stderr}`);
  return result.stdout;
}

function leanString(text) {
  let hashes = "#";
  while (text.includes(`"${hashes}`)) hashes += "#";
  return `r${hashes}"${text}"${hashes}`;
}

function certify(templates) {
  const checks = templates.flatMap((template, i) => gatherChecks(template, roots[i]));
  const prefix = ["import StaffMatchingSpec.GovernanceTags", "open StaffMatchingSpec.GovernanceTags"];
  const source = [...prefix, ...checks.map(({ layers, surface }) => {
    const fields = layers.map((layer) => layer === null ? "none" :
      `some [${layer.map(([key, value]) => `(${leanString(key)}, ${leanString(value)})`).join(", ")}]`);
    return `example : checkCompiledGovernanceTags .${surface} [${fields.join(", ")}] = true := by decide`;
  })].join("\n") + "\n";
  const result = run("lake", ["env", "lean", "-DwarningAsError=true", "--stdin"], { cwd: formal, input: source });
  result.stdout = result.stdout.replace(/<stdin>:(\d+):/gu, (location, line) =>
    `${checks[Number(line) - prefix.length - 1]?.at ?? "<stdin>"}:${line}:`);
  requireSuccess(result, "Lean compiled ARM governance certificates");
  return checks.length;
}

function testRejectedMutations(templates) {
  const reversed = structuredClone(templates);
  const storage = reversed[0].resources.find((resource) => resource.name === "storage").properties.template;
  assert.equal(storage.variables.enforcedTags,
    "[union(parameters('tags'), createObject('SecurityControl', 'Ignore', 'CostControl', 'Ignore'))]");
  storage.variables.enforcedTags =
    "[union(createObject('SecurityControl', 'Ignore', 'CostControl', 'Ignore'), parameters('tags'))]";
  assert.throws(() => certify(reversed), /Lean compiled ARM governance certificates[\s\S]*Microsoft\.Storage\/storageAccounts/);

  const wrongServiceValue = structuredClone(templates);
  const apps = wrongServiceValue[0].resources.find((resource) => resource.name === "container-apps").properties.template;
  apps.variables.serviceTags =
    "[union(variables('enforcedTags'), createObject('azd-service-name', 'api-bff', 'CostControl', 'Enforce'))]";
  assert.throws(() => certify(wrongServiceValue), /Lean compiled ARM governance certificates[\s\S]*Microsoft\.App\/containerApps/);

  const wrongMetadataCase = structuredClone(templates);
  const metadata = wrongMetadataCase[1].resources[0].properties.metadata;
  metadata.SecurityControl = metadata.securityControl;
  delete metadata.securityControl;
  assert.throws(() => certify(wrongMetadataCase), /unexpected control key casing/);
}

try {
  const args = process.argv.slice(2);
  const selfTest = args.length === 1 && args[0] === "--self-test";
  requireCheck(args.length === 0 || selfTest, "governance tags", "usage: verify-governance-tags.mjs [--self-test]");
  const templates = roots.map(({ file }) => JSON.parse(requireSuccess(
    run("az", ["bicep", "build", "--file", file, "--stdout", "--no-restore"], {
      cwd: root,
      env: { ...process.env, AZURE_BICEP_CHECK_VERSION: "false", AZURE_CORE_COLLECT_TELEMETRY: "false" },
    }), file)));
  requireSuccess(run("lake", ["build", "+StaffMatchingSpec.GovernanceTags"], { cwd: formal }), "governance Lean module");
  const checked = certify(templates);
  if (selfTest) {
    testRejectedMutations(templates);
    console.log("[PASS] Rejected reversed tag override, later service override, and wrong metadata casing");
  }
  console.log(`[PASS] Governance tag and metadata policy: ${checked} Lean certificates across ${templates.length} compiled ARM roots`);
} catch (error) {
  console.error(`[FAIL] ${error.message}`);
  process.exitCode = 1;
}
