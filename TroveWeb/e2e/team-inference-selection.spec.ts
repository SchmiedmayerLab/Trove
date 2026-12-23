// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { resolve } from "node:path";
import { expect, type Page, test } from "@playwright/test";
import { createServer, type ViteDevServer } from "vite";

const fixture = "/e2e/team-inference-selection.fixture.tsx";
const groupId = "41fb8aea-302b-4657-9cb2-100000000001";
const connectionId = "41fb8aea-302b-4657-9cb2-100000000002";
const submittedVersion = "41fb8aea-302b-4657-9cb2-100000000003";
const replacementVersion = "41fb8aea-302b-4657-9cb2-100000000004";
const matched =
  "Key submission recorded. The submitted version matched the team-owned key in the last connection check.";
const different =
  "Key submission recorded. The last connection check did not show the submitted version as the team-owned key.";

let server: ViteDevServer | undefined;
let origin: string;

test.beforeAll(async () => {
  const root = resolve(import.meta.dirname, "..");
  server = await createServer({
    configFile: false,
    root,
    resolve: { alias: { "@": resolve(root, "src") } },
    // A separate dependency cache keeps other Vite servers from reloading this page.
    cacheDir: resolve(
      root,
      `node_modules/.vite-team-inference-selection-${process.env.TEST_PARALLEL_INDEX ?? "0"}`,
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

const mountSelection = async (page: Page, versionAfterWrite: string) => {
  const fixtureUrl = new URL("/team-inference-selection", origin).href;
  const connection = new URL(
    `/api/v0/groups/${groupId}/inference-connections/${connectionId}`,
    origin,
  ).href;
  const metadata = {
    connectionId,
    routeId: "fixture",
    routeGeneration: "4",
    evidenceSHA256: "a".repeat(64),
    status: "inactive",
    label: "Fixture connection",
  };
  const epoch = "41fb8aea-302b-4657-9cb2-100000000005";
  const assignment = {
    id: "41fb8aea-302b-4657-9cb2-100000000006",
    versionId: "41fb8aea-302b-4657-9cb2-100000000007",
    label: "Platform grant",
  };
  let credentialVersion: string | undefined;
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
      body: `<!doctype html><html lang="en"><body><script type="module" src="${fixture}"></script></body></html>`,
    }),
  );
  await page.route(connection, (route) =>
    route.fulfill({ json: { ...metadata, credentialVersion } }),
  );
  await page.route(`${connection}/credential-selection?*`, (route) =>
    route.fulfill({
      json: {
        choices: [assignment],
        supportsTeamOwnedCredential: true,
        credentialSelectionId: credentialVersion ? epoch : undefined,
      },
    }),
  );
  await page.route(`${connection}/rotate-credential`, (route) => {
    credentialVersion = versionAfterWrite;
    return route.fulfill({
      json: { ...metadata, credentialVersion: submittedVersion },
    });
  });

  await page.goto(fixtureUrl);
  const key = page.getByLabel("Team-owned API key");
  await key.fill("synthetic-first");
  await page.getByRole("button", { name: "Install API key" }).click();
  await expect(key).toHaveValue("");

  return async (version: string) => {
    credentialVersion = version;
    const read = page.waitForResponse(
      (response) =>
        response.url() === connection && response.request().method() === "GET",
    );
    const refresh = page.getByRole("button", {
      name: "Refresh route and connection",
    });
    await refresh.click();
    expect(await (await read).json()).toMatchObject({
      credentialVersion: version,
    });
    await expect(refresh).toBeEnabled();
  };
};

const expectInstalledTeamKey = async (page: Page) => {
  await expect(page.getByText("Team-owned API key installed.")).toBeVisible();
  await expect(
    page.getByRole("button", { name: "Replace API key" }),
  ).toBeEnabled();
};

test("keeps the receipt matched on a same-version refresh and updates it when the installed key changes", async ({
  page,
}) => {
  const refresh = await mountSelection(page, submittedVersion);
  await expect(page.getByText(matched)).toBeVisible();
  await expectInstalledTeamKey(page);

  await refresh(submittedVersion);
  await expect(page.getByText(matched)).toBeVisible();
  await expectInstalledTeamKey(page);

  await refresh(replacementVersion);
  await expect(page.getByText(different)).toBeVisible();
  await expect(page.getByText(matched)).toHaveCount(0);
  await expectInstalledTeamKey(page);
});

test("shows a different installed key on the first check after a write", async ({
  page,
}) => {
  await mountSelection(page, replacementVersion);
  await expect(page.getByText(different)).toBeVisible();
  await expect(page.getByText(matched)).toHaveCount(0);
  await expectInstalledTeamKey(page);
});

test("clears a receipt when its mounted session ends", async ({ page }) => {
  await mountSelection(page, submittedVersion);
  await expect(page.getByText(matched)).toBeVisible();

  await page.getByRole("button", { name: "End fixture session" }).click();
  await expect(page.getByText(matched)).toHaveCount(0);
});
