// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { resolve } from "node:path";
import { expect, type Page, test } from "@playwright/test";
import { createServer, type ViteDevServer } from "vite";

const fixture = "/e2e/navigation-blocker.fixture.tsx";
const studyPath = "/api/v0/studies/41fb8aea-302b-4657-9cb2-200000000001";
const root = resolve(import.meta.dirname, "..");

let server: ViteDevServer | undefined;
let origin: string;

test.beforeAll(async () => {
  server = await createServer({
    configFile: false,
    root,
    resolve: { alias: { "@": resolve(root, "src") } },
    // A separate dependency cache keeps other Vite servers from reloading this page.
    cacheDir: resolve(
      root,
      `node_modules/.vite-navigation-blocker-${process.env.TEST_PARALLEL_INDEX ?? "0"}`,
    ),
    optimizeDeps: { entries: [fixture.slice(1)] },
    server: { host: "127.0.0.1", port: 0 },
  });
  await server.listen();
  const url = server.resolvedUrls?.local[0];
  if (!url) throw new Error("Component fixture server did not start.");
  origin = url;
});

test.afterAll(async () => {
  await server?.close();
});

/** A response that waits until the test releases it. */
const gate = () => {
  let release: () => void = () => undefined;
  const released = new Promise<void>((resolve) => {
    release = resolve;
  });
  return { released, release };
};

/** Mounts the form with a save and a following read of the study that wait for their release. */
const mountForm = async (page: Page, saveStatus = 200) => {
  const fixtureUrl = new URL("/navigation-blocker", origin).href;
  const save = gate();
  const refresh = gate();
  let isSaved = false;
  await page.addInitScript(() => {
    window.__ENV__ = {
      VITE_API_BASE_PATH: location.origin,
      VITE_KEYCLOAK_URL: location.origin,
      VITE_KEYCLOAK_REALM: "fixture",
      VITE_KEYCLOAK_CLIENT_ID: "fixture",
    };
  });
  await page.route(fixtureUrl, (route) =>
    route.fulfill({
      contentType: "text/html",
      body: `<!doctype html><html lang="en"><head><title>Navigation blocker</title></head><body><script type="module" src="${fixture}"></script></body></html>`,
    }),
  );
  await page.route(new URL(studyPath, origin).href, async (route) => {
    if (route.request().method() === "PATCH") {
      await save.released;
      isSaved = saveStatus === 200;
      return route.fulfill({
        status: saveStatus,
        json: isSaved ? {} : { title: "Unavailable", status: saveStatus },
      });
    }
    if (isSaved) await refresh.released;
    return route.fulfill({ json: {} });
  });
  await page.goto(fixtureUrl);
  await page.getByRole("textbox", { name: "Icon" }).fill("heart");
  return { finishSave: save.release, finishRefresh: refresh.release };
};

const dialog = (page: Page) =>
  page.getByRole("dialog", { name: "Leave this page?" });
const otherPage = (page: Page) =>
  page.getByRole("heading", { name: "Other page" });

const saveAndFollowLink = async (page: Page) => {
  await page.getByRole("button", { name: "Save", exact: true }).click();
  await page.getByRole("link", { name: "Other page" }).click();
  await expect(dialog(page)).toBeVisible();
};

test.describe("navigation blocker", () => {
  test("follows a link chosen during a save once the save has finished", async ({
    page,
  }) => {
    const { finishSave, finishRefresh } = await mountForm(page);
    await saveAndFollowLink(page);
    finishSave();
    finishRefresh();
    await expect(otherPage(page)).toBeVisible();
    await expect(dialog(page)).toHaveCount(0);
  });

  test("follows a link chosen while the saved study is read again", async ({
    page,
  }) => {
    const { finishSave, finishRefresh } = await mountForm(page);
    finishSave();
    const saved = page.waitForResponse(
      (response) => response.request().method() === "PATCH",
    );
    await page.getByRole("button", { name: "Save", exact: true }).click();
    await saved;
    await page.getByRole("link", { name: "Other page" }).click();
    await expect(dialog(page)).toBeVisible();
    finishRefresh();
    await expect(otherPage(page)).toBeVisible();
  });

  test("stays on the page when the save fails", async ({ page }) => {
    const { finishSave } = await mountForm(page, 503);
    await saveAndFollowLink(page);
    finishSave();
    await expect(page.getByText("Error saving study")).toBeVisible();
    await expect(dialog(page)).toBeVisible();
    await dialog(page).getByRole("button", { name: "Stay" }).click();
    await expect(dialog(page)).toHaveCount(0);
    await expect(page.getByRole("textbox", { name: "Icon" })).toHaveValue(
      "heart",
    );
  });

  test("stays on the page after the researcher chose to stay", async ({
    page,
  }) => {
    const { finishSave, finishRefresh } = await mountForm(page);
    await saveAndFollowLink(page);
    await dialog(page).getByRole("button", { name: "Stay" }).click();
    finishSave();
    finishRefresh();
    await expect(page.getByRole("textbox", { name: "Icon" })).toBeEnabled();
    await expect(otherPage(page)).toHaveCount(0);
  });
});
