import { writeFile } from "node:fs/promises";
import AxeBuilder from "@axe-core/playwright";
import { expect, test } from "./fixtures.mjs";

async function checkLayout(page, width) {
  const layout = await page.evaluate(() => {
    const viewport = document.documentElement.clientWidth;
    return {
      viewport,
      page: document.documentElement.scrollWidth,
      clipped: ["job-search-pane", "job-candidates-pane", "candidate-detail-pane"].filter((id) => {
        const rect = document.getElementById(id).getBoundingClientRect();
        return rect.left < 0 || rect.right > viewport + 1;
      }),
    };
  });
  expect.soft(layout.viewport, "emulated CSS viewport").toBe(width);
  expect.soft(layout.page, "page width").toBeLessThanOrEqual(layout.viewport);
  expect.soft(layout.clipped, "operator panes clipped by the viewport").toEqual([]);
}

test("operator workspace fits the viewport and has no serious WCAG 2.2 AA violations", async (
  { page },
  testInfo,
) => {
  await page.goto("/");
  await expect(page.locator("#selected-job-detail h2")).toBeVisible();
  await expect(page.locator("#candidate-pii-panel")).toBeVisible();

  await page.screenshot({ path: testInfo.outputPath("operator-workspace.png") });
  const { width, height } = page.viewportSize();
  await checkLayout(page, width);

  const { violations } = await new AxeBuilder({ page })
    .withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa", "wcag22a", "wcag22aa"])
    .analyze();
  const findings = violations.map(({ id, impact, nodes }) => ({
    id,
    impact,
    nodes: nodes.map(({ target, failureSummary }) => ({ target, failureSummary })),
  }));
  const report = testInfo.outputPath("wcag22aa.json");
  await writeFile(report, JSON.stringify(findings, null, 2));
  await testInfo.attach("wcag22aa", { path: report, contentType: "application/json" });
  const serious = findings.filter(({ impact }) => impact === "serious" || impact === "critical");
  expect.soft(serious.map(({ id, nodes }) => `${id} (${nodes.length})`)).toEqual([]);

  const second = page.locator(".btn-inspect-cand").nth(1);
  await expect(second).toHaveAttribute("aria-pressed", "false");
  await second.press("Enter");
  await expect(second).toHaveAttribute("aria-pressed", "true");
  await expect(second).toBeFocused();
  await expect(page.locator('.btn-inspect-cand[aria-pressed="true"]')).toHaveCount(1);

  const topLegendButton = page.locator(".radar-legend-item").first();
  await expect(topLegendButton).toHaveAttribute("aria-pressed", "false");
  await topLegendButton.press("Space");
  await expect(topLegendButton).toHaveAttribute("aria-pressed", "true");
  await expect(topLegendButton).toBeFocused();

  const additionalWidths = { 1440: [1280, 1920], 1024: [768], 390: [375] };
  for (const narrowerOrWider of additionalWidths[width] ?? []) {
    await page.setViewportSize({ width: narrowerOrWider, height });
    await checkLayout(page, narrowerOrWider);
  }
});
