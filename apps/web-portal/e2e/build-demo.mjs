import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";

export const repository = fileURLToPath(new URL("../../../", import.meta.url));

export default function buildDemo() {
  const output = execFileSync("cargo", [
    "build", "--locked", "-p", "staff-matching-api-bff",
    "--example", "browser_demo", "--message-format=json-render-diagnostics",
  ], {
    cwd: repository,
    encoding: "utf8",
    stdio: ["ignore", "pipe", "inherit"],
    maxBuffer: 8 * 1024 * 1024,
  });
  const demo = output.trim().split("\n").map((line) => JSON.parse(line)).find(
    (message) => message.reason === "compiler-artifact" &&
      message.target.name === "browser_demo" && message.target.kind.includes("example"),
  );
  if (!demo?.executable) throw new Error("Cargo did not provide the browser demo executable");
  process.env.PORTAL_E2E_DEMO_BINARY = demo.executable;
}
