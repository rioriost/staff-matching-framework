import { test } from "vitest";

test("web portal DOM and API contracts", async () => {
  await import("./verify-ui-contract.mjs");
});
