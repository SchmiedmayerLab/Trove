//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { expect, parseLightness, test } from "./fixtures";

// The provider resolves the scheme and the palette supplies the values. Both halves have been
// broken before: the provider defaulted to light, and the semantic tokens were baked into the
// utilities at build time so overriding them had no effect.
test.describe("colour scheme", () => {
  test("follows an operating system set to dark", async ({ page }) => {
    await page.emulateMedia({ colorScheme: "dark" });
    await page.goto("/");
    // Authentication initializes after document load; wait for the app, not a theme change.
    await page.getByTestId("app-surface").waitFor({ state: "visible" });

    const themed = page.locator("[data-grove-color-scheme]").first();
    await expect(themed).toHaveAttribute("data-grove-color-scheme", "dark");
    await expect(themed).toHaveAttribute(
      "data-grove-color-scheme-preference",
      "system",
    );

    const background = await page
      .getByTestId("app-surface")
      .evaluate((element) => getComputedStyle(element).backgroundColor);
    expect(parseLightness(background)).toBeLessThan(0.5);
  });

  test("follows an operating system set to light", async ({ page }) => {
    await page.emulateMedia({ colorScheme: "light" });
    await page.goto("/");
    await page.getByTestId("app-surface").waitFor({ state: "visible" });

    const themed = page.locator("[data-grove-color-scheme]").first();
    await expect(themed).toHaveAttribute("data-grove-color-scheme", "light");

    const background = await page
      .getByTestId("app-surface")
      .evaluate((element) => getComputedStyle(element).backgroundColor);
    expect(parseLightness(background)).toBeGreaterThan(0.5);
  });
});
