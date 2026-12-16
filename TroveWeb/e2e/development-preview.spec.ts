//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import type { Page } from "@playwright/test";
import { expect, parseLightness, test } from "./fixtures";

/** Enables the marking in the served runtime configuration and keeps every other setting. */
const enablePreview = (page: Page) =>
  page.route("**/env.js", async (route) => {
    const response = await route.fetch();
    await route.fulfill({
      response,
      body: `${await response.text()}\nwindow.__ENV__.VITE_DEVELOPMENT_PREVIEW = "true";\n`,
    });
  });

const open = async (page: Page) => {
  await page.goto("/");
  await page.getByTestId("app-surface").waitFor({ state: "visible" });
  return page.getByRole("region", { name: "Development preview" });
};

test.describe("development preview", () => {
  test("is not marked by default", async ({ page }) => {
    const notice = await open(page);
    await expect(notice).toHaveCount(0);
  });

  for (const colorScheme of ["light", "dark"] as const) {
    test(`is marked and readable in ${colorScheme} appearance`, async ({
      page,
    }) => {
      await page.emulateMedia({ colorScheme });
      await enablePreview(page);
      const notice = await open(page);
      await expect(notice).toBeInViewport({ ratio: 1 });
      await expect(notice).toContainText(
        "Development preview. This instance is for testing, and its data may be reset at any time.",
      );
      const [text, background] = await notice.evaluate((element) => {
        const style = getComputedStyle(element);
        return [style.color, style.backgroundColor];
      });
      expect(
        Math.abs(parseLightness(text) - parseLightness(background)),
      ).toBeGreaterThan(0.5);
    });
  }

  test("stays in view in right-to-left layout", async ({ page }) => {
    await enablePreview(page);
    const notice = await open(page);
    await page.evaluate(() => {
      document.documentElement.dir = "rtl";
    });
    await expect(notice).toHaveCSS("direction", "rtl");
    await expect(notice).toBeInViewport({ ratio: 1 });
  });
});
