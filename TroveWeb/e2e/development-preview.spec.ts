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

  test("is read before the page and does not make the dashboard scroll", async ({
    researcherPage: page,
  }) => {
    await enablePreview(page);
    await page.reload();
    await page.getByRole("button", { name: "User menu" }).waitFor();
    const notice = page.getByRole("region", { name: "Development preview" });
    await expect(notice).toBeInViewport({ ratio: 1 });
    const layout = await page.evaluate(() => {
      const surface = document.querySelector('[data-testid="app-surface"]');
      const wrapper = document.querySelector('[data-slot="sidebar-wrapper"]');
      const notice = surface?.querySelector("section");
      if (!surface || !wrapper || !notice) throw new Error("layout not found");
      return {
        firstChild: surface.firstElementChild === notice,
        minHeight: parseFloat(getComputedStyle(wrapper).minHeight),
        noticeHeight: notice.getBoundingClientRect().height,
        viewportHeight: window.innerHeight,
      };
    });
    expect(layout.firstChild).toBe(true);
    // The dashboard fills the viewport above the notice, so short pages do not scroll.
    expect(layout.minHeight + layout.noticeHeight).toBeCloseTo(
      layout.viewportHeight,
      0,
    );
  });

  test("stays at the bottom edge above the end of a long page", async ({
    page,
  }) => {
    await page.setViewportSize({ width: 390, height: 844 });
    await enablePreview(page);
    const notice = await open(page);
    // Fixed, unlike sticky, keeps it on the edge while Safari bounces the end of the page.
    await expect(notice).toHaveCSS("position", "fixed");
    // The surface reserves the notice height once the notice has measured itself.
    await expect
      .poll(() =>
        page.evaluate(() =>
          getComputedStyle(document.documentElement).getPropertyValue(
            "--development-preview-height",
          ),
        ),
      )
      .not.toBe("");
    await page.evaluate(() => {
      const routed = document.querySelector(
        '[data-testid="app-surface"] > :last-child',
      );
      const end = document.createElement("p");
      end.id = "page-end";
      end.textContent = "End of the page";
      end.style.paddingTop = "3000px";
      routed?.append(end);
    });
    await page.evaluate(() =>
      window.scrollTo(0, document.documentElement.scrollHeight),
    );
    await expect(notice).toBeInViewport({ ratio: 1 });
    const layout = await page.evaluate(() => {
      const end = document.getElementById("page-end")?.getBoundingClientRect();
      const notice = document
        .querySelector('[data-testid="development-preview"]')
        ?.getBoundingClientRect();
      if (!end || !notice) throw new Error("layout not found");
      return {
        endBottom: end.bottom,
        noticeTop: notice.top,
        noticeBottom: notice.bottom,
        viewportHeight: document.documentElement.clientHeight,
      };
    });
    // The notice sits on the bottom edge, and the surface keeps the last content above it.
    expect(layout.noticeBottom).toBeCloseTo(layout.viewportHeight, 0);
    expect(layout.endBottom).toBeLessThanOrEqual(layout.noticeTop);
  });

  test("prints after the page at its own height", async ({ page }) => {
    await enablePreview(page);
    const notice = await open(page);
    const screenHeight = await notice.evaluate(
      (element) => element.getBoundingClientRect().height,
    );
    await page.emulateMedia({ media: "print" });
    await expect(notice).toHaveCSS("position", "static");
    const layout = await page.evaluate(() => {
      const surface = document.querySelector('[data-testid="app-surface"]');
      const routed = surface?.lastElementChild?.getBoundingClientRect();
      const notice = document
        .querySelector('[data-testid="development-preview"]')
        ?.getBoundingClientRect();
      if (!surface || !routed || !notice) throw new Error("layout not found");
      return {
        routedBottom: routed.bottom,
        noticeTop: notice.top,
        noticeHeight: notice.height,
        padding: parseFloat(getComputedStyle(surface).paddingBottom),
      };
    });
    expect(layout.noticeTop).toBeGreaterThanOrEqual(layout.routedBottom);
    expect(layout.noticeHeight).toBeCloseTo(screenHeight, 0);
    expect(layout.padding).toBe(0);
  });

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
