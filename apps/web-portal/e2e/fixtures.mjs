import { spawn } from "node:child_process";
import { once } from "node:events";
import { createInterface } from "node:readline";
import { expect, test as base } from "@playwright/test";
import { repository } from "./build-demo.mjs";

export { expect };

export const test = base.extend({
  baseURL: async ({}, use) => {
    const demo = spawn(process.env.PORTAL_E2E_DEMO_BINARY, [], {
      cwd: repository,
      env: { WEB_PORTAL_DIR: "apps/web-portal/dist" },
      stdio: ["ignore", "pipe", "inherit"],
    });
    const exit = new Promise((resolve) => {
      demo.once("close", resolve);
    });
    const lines = createInterface({ input: demo.stdout });
    try {
      const [address] = await Promise.race([
        once(lines, "line", { signal: AbortSignal.timeout(20_000) }),
        once(demo, "close").then(([code]) => {
          throw new Error(`Browser demo exited before reporting its address (code ${code})`);
        }),
      ]);
      if (!/^127\.0\.0\.1:[1-9][0-9]{0,4}$/.test(address)) {
        throw new Error(`Browser demo did not report a loopback address: ${address}`);
      }
      const origin = `http://${address}`;
      const health = await fetch(`${origin}/api/v1/health`, { signal: AbortSignal.timeout(5_000) });
      if (!health.ok) throw new Error(`Seeded demo health returned HTTP ${health.status}`);
      const status = await health.json();
      if (status.execution_mode !== "demo" ||
          status.horizon_db_wire_connection_state !== "DEMO_IN_MEMORY_MODE") {
        throw new Error("Seeded demo health check failed");
      }
      await use(origin);
    } finally {
      lines.close();
      demo.kill();
      await exit;
    }
  },
});
