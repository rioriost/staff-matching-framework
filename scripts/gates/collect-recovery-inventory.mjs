import { createHash } from "node:crypto";
import { realpathSync } from "node:fs";
import { basename, dirname, isAbsolute, join } from "node:path";
import { readBounded, readRegular } from "./read-regular-file.mjs";

const uuid = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
const scopeKeys = ["tenant_id", "recovery_id", "placement_generation"];
const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

function check(condition, message) {
  if (!condition) throw new Error(message);
}

function exactKeys(value, keys) {
  return value !== null && typeof value === "object" && !Array.isArray(value) &&
    Object.keys(value).length === keys.length && keys.every((key) => Object.hasOwn(value, key));
}

function readManifest(file, label) {
  const bytes = readBounded(file, 16 * 1024 ** 2, label);
  let value;
  let text;
  try {
    text = decoder.decode(bytes).replace(/\n$/, "");
    value = JSON.parse(text);
  } catch {
    throw new Error(`${label}: expected UTF-8 JSON`);
  }
  check(JSON.stringify(value) === text, `${label}: expected compact JSON without duplicate keys`);
  return value;
}

function isDocumentUri(uri) {
  if (typeof uri !== "string" || !uri.isWellFormed() || !uri.startsWith("https://") ||
      /[\s\\#\u0000-\u001f\u007f]/u.test(uri)) return false;
  const url = URL.parse(uri);
  if (!url || url.username || url.password || url.pathname === "/") return false;
  const query = Array.from(url.searchParams);
  return !uri.includes("?") || (query.length === 1 && ["versionid", "snapshot"].includes(query[0][0]) &&
    /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,7})?Z$/.test(query[0][1]));
}

function fingerprint(base, { uri, file }, label) {
  check(isDocumentUri(uri), `${label}: expected a credential-free HTTPS document reference`);
  check(typeof file === "string" && file.isWellFormed() && !isAbsolute(file) && !/[\\\u0000-\u001f\u007f]/u.test(file) &&
    file.split("/").every((part) => part !== "" && part !== "." && part !== ".."),
  `${label}: expected a relative snapshot file path`);
  const path = join(base, file);
  let actual;
  try {
    actual = realpathSync(path);
  } catch (error) {
    throw new Error(`${label}: cannot resolve snapshot file (${error.code})`);
  }
  check(actual === path, `${label}: symlinks are not snapshot files`);
  const content = createHash("sha256");
  readRegular(path, 1024 ** 3, label, (bytes) => content.update(bytes));
  const reference = createHash("sha256").update(uri, "utf8").digest();
  return createHash("sha256").update(reference).update(content.digest()).digest("hex");
}

function collect(path, source, scope) {
  const label = `${source} manifest`;
  let base;
  try {
    base = realpathSync(dirname(path));
  } catch (error) {
    throw new Error(`${label}: cannot resolve staging directory (${error.code})`);
  }
  const manifest = readManifest(join(base, basename(path)), label);
  check(exactKeys(manifest, [...scopeKeys, "source", "complete", "documents"]) &&
    manifest.source === source && manifest.complete === true && Array.isArray(manifest.documents),
  `${label}: expected an explicitly complete ${source} snapshot`);
  check(typeof manifest.tenant_id === "string" && manifest.tenant_id.toLowerCase() === scope.tenant_id &&
    typeof manifest.recovery_id === "string" && manifest.recovery_id.toLowerCase() === scope.recovery_id &&
    manifest.placement_generation === scope.placement_generation, `${label}: snapshot does not match the requested recovery scope`);
  const ids = new Set();
  const documents = manifest.documents.map((document, i) => {
    const entry = `${label} documents[${i}]`;
    check(exactKeys(document, ["contract_id", "uri", "file"]) && typeof document.contract_id === "string" &&
      uuid.test(document.contract_id), `${entry}: invalid document entry`);
    const id = document.contract_id.toLowerCase();
    check(!ids.has(id), `${entry}: duplicate contract identity`);
    ids.add(id);
    return { contract_id: id, fingerprint: fingerprint(base, document, entry) };
  });
  documents.sort((a, b) => a.contract_id < b.contract_id ? -1 : a.contract_id > b.contract_id ? 1 : 0);
  return { ...scope, complete: true, documents };
}

try {
  const args = process.argv.slice(2);
  check(args.length === 5,
    "Usage: node scripts/gates/collect-recovery-inventory.mjs TENANT_ID RECOVERY_ID GENERATION BLOB_MANIFEST ONELAKE_MANIFEST");
  const [tenant, recovery, generation, blobManifest, onelakeManifest] = args;
  check(uuid.test(tenant) && uuid.test(recovery) && /^[1-9][0-9]*$/.test(generation) &&
    Number.isSafeInteger(Number(generation)), "Expected tenant and recovery UUIDs and a positive safe-integer generation");
  const scope = { tenant_id: tenant.toLowerCase(), recovery_id: recovery.toLowerCase(), placement_generation: Number(generation) };
  const blob = collect(blobManifest, "blob", scope);
  const onelake = collect(onelakeManifest, "onelake", scope);
  process.stdout.write(`${JSON.stringify({ blob, onelake })}\n`);
} catch (error) {
  console.error(`[FAIL] ${error.message}`);
  process.exitCode = 1;
}
