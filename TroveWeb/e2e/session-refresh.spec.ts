// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import type { Page, Request } from "@playwright/test";
import { z } from "zod";
import { expect, openNewStudyDialog, signInResearcher, test } from "./fixtures";

const tokenEndpoint = "**/protocol/openid-connect/token";

const isRefresh = (request: Request) =>
  request.method() === "POST" &&
  new URL(request.url()).pathname.endsWith("/protocol/openid-connect/token") &&
  new URLSearchParams(request.postData() ?? "").get("grant_type") ===
    "refresh_token";

const isStudyCreation = (request: Request) =>
  request.method() === "POST" &&
  /^\/api\/v0\/groups\/[^/]+\/studies$/.test(new URL(request.url()).pathname);

const trackStudyCreations = (page: Page) => {
  const creations: Request[] = [];
  page.on("request", (request) => {
    if (isStudyCreation(request)) creations.push(request);
  });
  return creations;
};

// Holds every refresh grant at the token endpoint until the returned function runs.
const holdRefresh = async (page: Page) => {
  let release!: () => void;
  const hold = new Promise<void>((resolve) => {
    release = resolve;
  });
  await page.route(tokenEndpoint, async (route) => {
    if (isRefresh(route.request())) await hold;
    await route.continue();
  });
  return release;
};

const rejectRefresh = (page: Page, status: 400 | 503, error: string) =>
  page.route(tokenEndpoint, async (route) => {
    if (!isRefresh(route.request())) {
      await route.continue();
      return;
    }
    await route.fulfill({
      status,
      contentType: "application/json",
      body: JSON.stringify({ error }),
    });
  });

test.describe("session renewal", () => {
  test.beforeEach(async ({ page }) => {
    // Install before Keycloak creates its expiry timer. Only browser time moves;
    // the disposable provider still issues and verifies real signed tokens.
    await page.clock.install();
    await signInResearcher(page);
    await expect(page.getByRole("button", { name: "User menu" })).toBeVisible({
      timeout: 15_000,
    });
    await expect(
      page.getByText("Schmiedmayer Lab", { exact: true }),
    ).toBeVisible();
  });

  test("keeps the dashboard and its open form during renewal and continues authenticated study authoring", async ({
    page,
  }, testInfo) => {
    const release = await holdRefresh(page);
    const creations = trackStudyCreations(page);
    const title = `Renewal E2E ${Date.now()}-${testInfo.project.name}`;
    await openNewStudyDialog(page);
    const titleField = page.getByLabel("Study title");
    await titleField.fill(title);
    const renewalStarted = page.waitForRequest(isRefresh);
    const renewal = page.waitForResponse((response) =>
      isRefresh(response.request()),
    );
    const created = page.waitForResponse((response) =>
      isStudyCreation(response.request()),
    );
    try {
      // The development realm's access-token lifetime is 24 hours. Keycloak's
      // expiry timer starts the renewal; the page clock then runs at real rate,
      // and the held renewal must finish within the dashboard's renewal bound.
      await page.clock.fastForward("25:00:00");
      await renewalStarted;
      await page.getByRole("button", { name: "Create study" }).click();
      await expect(titleField).toHaveValue(title);
      await expect(page.getByText("Your session expired.")).toHaveCount(0);
      expect(creations, "Study creation must wait for the renewal").toEqual([]);
    } finally {
      release();
    }
    const renewed = await renewal;
    expect(renewed.status()).toBe(200);
    const { access_token: accessToken } = z
      .object({ access_token: z.string().min(1) })
      .parse(await renewed.json());

    const creation = await created;
    expect(creation.status()).toBe(201);
    expect(creations).toHaveLength(1);
    // Keep credentials out of assertion output, including on failure.
    expect(
      (await creation.request().headerValue("authorization")) ===
        `Bearer ${accessToken}`,
      "Study creation must use the renewed bearer credential",
    ).toBe(true);
    await expect(
      page.getByRole("button", { name: title, exact: true }),
    ).toBeVisible();
    await expect(page.getByRole("button", { name: "User menu" })).toBeVisible();
    await expect(
      page.getByRole("button", { name: "Continue to sign in" }),
    ).toHaveCount(0);
  });

  test("hides the dashboard when renewal outlasts its bound and sends no study creation afterwards", async ({
    page,
  }) => {
    const release = await holdRefresh(page);
    const creations = trackStudyCreations(page);
    await openNewStudyDialog(page);
    await page.getByLabel("Study title").fill(`Bounded renewal ${Date.now()}`);
    const renewalStarted = page.waitForRequest(isRefresh);
    const renewal = page.waitForResponse((response) =>
      isRefresh(response.request()),
    );
    try {
      await page.clock.fastForward("25:00:00");
      await renewalStarted;
      await page.getByRole("button", { name: "Create study" }).click();
      await expect(page.getByLabel("Study title")).toBeVisible();
      await page.clock.fastForward("00:11");
      await expect(page.getByText("Your session expired.")).toBeVisible();
      await expect(page.getByLabel("Study title")).toHaveCount(0);
      await expect(page.getByRole("button", { name: "User menu" })).toHaveCount(
        0,
      );
      await expect(
        page.getByText("Schmiedmayer Lab", { exact: true }),
      ).toHaveCount(0);
    } finally {
      release();
    }
    expect((await renewal).status()).toBe(200);
    // A late renewal of the same session reopens the dashboard without the form.
    await expect(page.getByRole("button", { name: "User menu" })).toBeVisible();
    await expect(page.getByText("Your session expired.")).toHaveCount(0);
    await expect(page.getByLabel("Study title")).toHaveCount(0);
    expect(creations, "The cancelled request must not be sent").toEqual([]);
  });

  test("closes the dashboard when the identity provider ended the session in another tab", async ({
    page,
  }) => {
    const other = await page.context().newPage();
    await other.goto(page.url());
    await other.getByRole("button", { name: "User menu" }).click();
    await other.getByRole("menuitem", { name: "Sign out" }).click();
    await other.waitForURL(new URL("/sign-in", page.url()).href, {
      waitUntil: "load",
    });
    await other.close();
    // This tab still shows its dashboard until its next renewal.
    await expect(page.getByRole("button", { name: "User menu" })).toBeVisible();

    const renewal = page.waitForResponse((response) =>
      isRefresh(response.request()),
    );
    await page.clock.fastForward("25:00:00");
    // The provider refuses the refresh grant of the ended session.
    expect((await renewal).status()).toBe(400);
    await expect(
      page.getByText("Your session ended or its permissions changed."),
    ).toBeVisible();
    await expect(page.getByRole("button", { name: "User menu" })).toHaveCount(
      0,
    );
    await expect(
      page.getByText("Schmiedmayer Lab", { exact: true }),
    ).toHaveCount(0);
  });

  test("closes the dashboard when renewal receives HTTP 400", async ({
    page,
  }) => {
    await rejectRefresh(page, 400, "invalid_grant");
    const renewal = page.waitForResponse((response) =>
      isRefresh(response.request()),
    );
    await page.clock.fastForward("25:00:00");
    expect((await renewal).status()).toBe(400);
    await expect(
      page.getByText("Your session ended or its permissions changed."),
    ).toBeVisible();
    await expect(
      page.getByRole("button", { name: "Continue to sign in" }),
    ).toBeVisible();
    await expect(page.getByRole("button", { name: "User menu" })).toHaveCount(
      0,
    );
    await expect(
      page.getByRole("link", { name: "Components", exact: true }),
    ).toHaveCount(0);
  });

  test("reconnects an expired session after HTTP 503 without signing in again", async ({
    page,
  }) => {
    const dashboardURL = page.url();
    await rejectRefresh(page, 503, "temporarily_unavailable");
    await page.clock.fastForward("25:00:00");
    await expect(page.getByText("Your session expired.")).toBeVisible();
    const reconnect = page.getByRole("button", { name: "Reconnect" });
    await reconnect.click();
    await expect(page.getByText("Unable to renew your session.")).toBeVisible();
    await page.unroute(tokenEndpoint);
    await reconnect.click();
    await expect(page.getByRole("button", { name: "User menu" })).toBeVisible();
    await expect(page).toHaveURL(dashboardURL);
  });

  test("hides the expired dashboard after HTTP 503 and retries session closure", async ({
    page,
  }) => {
    const dashboardURL = page.url();
    const userMenu = page.getByRole("button", { name: "User menu" });
    await rejectRefresh(page, 503, "temporarily_unavailable");
    const failedRenewal = page.waitForResponse((response) =>
      isRefresh(response.request()),
    );
    await page.clock.fastForward("25:00:00");
    const unavailable = await failedRenewal;
    expect(unavailable.status()).toBe(503);
    await unavailable.finished();
    await page.unroute(tokenEndpoint);
    await expect(page).toHaveURL(dashboardURL);
    await expect(page.getByText("Your session expired.")).toBeVisible();
    await expect(userMenu).toHaveCount(0);
    const group = page.getByText("Schmiedmayer Lab", { exact: true });
    await expect(group).toHaveCount(0);

    const fencePath = "/exports/browser-downloads/close-session";
    const isFence = (request: Request) =>
      request.method() === "POST" &&
      new URL(request.url()).pathname.endsWith(fencePath);
    let release!: () => void;
    const hold = new Promise<void>((resolve) => {
      release = resolve;
    });
    await page.route(`**${fencePath}`, async (route) => {
      if (isFence(route.request())) await hold;
      await route.continue();
    });

    const renewal = page.waitForResponse((response) =>
      isRefresh(response.request()),
    );
    const fenceRequest = page.waitForRequest(isFence);
    let fenceConfirmed = false;
    const fenceResponse = page.waitForResponse((response) => {
      if (!isFence(response.request())) return false;
      fenceConfirmed = response.status() === 204;
      return true;
    });
    let confirmedAtLogout = false;
    const logout = page.waitForRequest((request) => {
      if (
        request.method() !== "POST" ||
        !new URL(request.url()).pathname.endsWith(
          "/protocol/openid-connect/logout",
        )
      )
        return false;
      confirmedAtLogout = fenceConfirmed;
      return true;
    });

    try {
      await page.getByRole("button", { name: "Retry sign out" }).click();
      const renewed = await renewal;
      expect(renewed.status()).toBe(200);
      const { access_token: accessToken } = z
        .object({ access_token: z.string().min(1) })
        .parse(await renewed.json());
      const request = await fenceRequest;
      expect(
        (await request.headerValue("authorization")) ===
          `Bearer ${accessToken}`,
        "Session closure must use the renewed bearer credential",
      ).toBe(true);
      await expect(page).toHaveURL(dashboardURL);
      await expect(userMenu).toHaveCount(0);
      await expect(group).toHaveCount(0);
    } finally {
      release();
    }

    expect((await fenceResponse).status()).toBe(204);
    await logout;
    expect(
      confirmedAtLogout,
      "Keycloak logout must follow the fence's 204",
    ).toBe(true);
    await page.waitForURL(new URL("/sign-in", dashboardURL).href, {
      waitUntil: "load",
    });
    await expect(
      page.getByRole("button", { name: "Sign into the dashboard" }),
    ).toBeVisible();
  });
});
