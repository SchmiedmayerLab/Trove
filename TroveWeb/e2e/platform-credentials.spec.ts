// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import type { Page, Request } from "@playwright/test";
import { z } from "zod";
import { expect, signInResearcher, test } from "./fixtures";

const platformPath = "/api/v0/platform/inference";
const credentialId = "c4997b39-7d38-4096-8377-958525af029c";
const teamId = "c4997b39-7d38-4096-8377-958525af029d";
const credentialRoute = {
  routeId: "fixture-route",
  routeGeneration: "1",
  evidenceSHA256: "a".repeat(64),
};
const activeRoute = {
  ...credentialRoute,
  model: "fixture-model",
  routeRevision: "fixture-revision",
  active: true,
};
const otherRoute = {
  ...activeRoute,
  routeId: "previous-default",
  active: false,
};
const credential = {
  id: credentialId,
  label: "Fixture credential",
  route: credentialRoute,
  revoked: false,
};

const tokenGrant = (request: Request) => {
  if (
    request.method() !== "POST" ||
    !new URL(request.url()).pathname.endsWith("/protocol/openid-connect/token")
  )
    return null;
  return new URLSearchParams(request.postData() ?? "").get("grant_type");
};

const defaultStates = ["missing", "inactive", "roster unavailable"] as const;

const mockPlatformInventory = async (
  page: Page,
  selectedDefault: (typeof defaultStates)[number],
) => {
  await page.route(`**${platformPath}/routes`, (route) =>
    route.fulfill({
      json: {
        routes:
          selectedDefault === "missing" ?
            [activeRoute]
          : [
              activeRoute,
              {
                ...otherRoute,
                active: selectedDefault === "roster unavailable",
              },
            ],
        defaultSettings: {
          revision: "c4997b39-7d38-4096-8377-958525af029e",
          selection: {
            routeId: otherRoute.routeId,
            routeGeneration: otherRoute.routeGeneration,
          },
        },
      },
    }),
  );
  await page.route(`**${platformPath}/credentials?*`, (route) =>
    route.fulfill({ json: [credential] }),
  );
};

const openPlatform = async (page: Page) => {
  await page.getByRole("button", { name: "User menu" }).click();
  await page
    .getByRole("menuitem", { name: "Platform inference routes" })
    .click();
  await expect(
    page.getByRole("heading", { name: credential.label }),
  ).toBeVisible();
};

for (const selectedDefault of defaultStates) {
  test(`grants a credential assignment by team ID when the selected default is ${selectedDefault}`, async ({
    researcherPage: page,
  }) => {
    await mockPlatformInventory(page, selectedDefault);
    const assignmentsPath = `${platformPath}/credentials/${credentialId}/assignments`;
    const rosterReads: string[] = [];
    await page.route(`**${platformPath}/default-route/teams?*`, (route) => {
      rosterReads.push(new URL(route.request().url()).pathname);
      return route.fulfill({ status: 503, json: {} });
    });
    await page.route(`**${assignmentsPath}?*`, (route) =>
      route.fulfill({ json: [] }),
    );
    await page.route(`**${assignmentsPath}/*`, (route) =>
      route.fulfill({ status: 204 }),
    );
    await openPlatform(page);
    await page
      .getByRole("button", { name: `Team assignments for ${credential.label}` })
      .click();
    await page.getByLabel("Team ID", { exact: true }).fill(teamId);
    const grant = page.waitForRequest(
      (request) =>
        request.method() === "PUT" &&
        new URL(request.url()).pathname.startsWith(`${assignmentsPath}/`),
    );
    await page.getByRole("button", { name: "Grant assignment" }).click();
    expect((await grant).postDataJSON()).toEqual({
      groupId: teamId,
      route: credentialRoute,
      active: true,
    });
    await expect(page.getByText("Team assignment granted.")).toBeVisible();
    if (selectedDefault === "roster unavailable")
      expect(rosterReads.length).toBeGreaterThan(0);
    else expect(rosterReads).toEqual([]);
  });
}

const checkCancelledCredentialWrite = async (
  page: Page,
  departure: "router" | "pagehide",
) => {
  await page.clock.install();
  let issuedAt = 0;
  const issued = page.waitForResponse((response) => {
    if (tokenGrant(response.request()) !== "authorization_code") return false;
    issuedAt = Date.now();
    return true;
  });
  await signInResearcher(page);
  const { access_token: accessToken } = z
    .object({ access_token: z.string().min(1) })
    .parse(await (await issued).json());
  const { iat, exp } = z
    .object({ iat: z.number().int(), exp: z.number().int() })
    .parse(
      JSON.parse(
        Buffer.from(accessToken.split(".")[1] ?? "", "base64url").toString(),
      ),
    );
  await mockPlatformInventory(page, "inactive");
  const writes: string[] = [];
  await page.route(
    `**${platformPath}/credentials/${credentialId}/revocation`,
    (route) => {
      writes.push(route.request().method());
      return route.fulfill({ status: 403, json: {} });
    },
  );
  await openPlatform(page);
  const platformURL = page.url();
  await page
    .getByRole("button", { name: `Revoke credential ${credential.label}` })
    .click();

  let signalRefresh: () => void = () => undefined;
  let releaseRefresh: () => void = () => undefined;
  const refreshing = new Promise<void>((resolve) => {
    signalRefresh = resolve;
  });
  const release = new Promise<void>((resolve) => {
    releaseRefresh = resolve;
  });
  await page.route("**/protocol/openid-connect/token", async (route) => {
    if (tokenGrant(route.request()) === "refresh_token") {
      signalRefresh();
      await release;
    }
    await route.continue();
  });
  try {
    // A request renews a token that expires within 30 seconds, so stop 20
    // seconds before the end of the token's lifetime. The held renewal starts
    // while the token is still valid. After expiry the dashboard stays visible
    // for at most 10 more seconds while a renewal is pending, so the dialog
    // stays in place for the steps below. The page clock runs at real rate.
    await page.clock.fastForward(
      (exp - iat - 20) * 1000 - (Date.now() - issuedAt),
    );
    await page
      .getByRole("dialog")
      .getByRole("button", { name: "Revoke credential" })
      .click();
    await refreshing;
    await expect(
      page.getByText("Updating platform credentials…"),
    ).toBeVisible();
    expect(writes).toEqual([]);
    if (departure === "router") {
      await page.goBack();
      await page.waitForURL((url) => url.href !== platformURL);
      // The next route can wait on the same refresh, so wait for the old write controls to leave.
      await expect(
        page.getByRole("button", {
          name: `Revoke credential ${credential.label}`,
          includeHidden: true,
        }),
      ).toHaveCount(0);
      await expect(page.getByRole("dialog")).toHaveCount(0);
    } else {
      // Dispatch the lifecycle events without unmounting the route.
      await page.evaluate(() => {
        window.dispatchEvent(
          new PageTransitionEvent("pagehide", { persisted: true }),
        );
      });
      await expect(page.getByRole("dialog")).toHaveCount(0);
      await expect(
        page.getByRole("heading", { name: credential.label }),
      ).toHaveCount(0);
      await expect(page).toHaveURL(platformURL);
      await page.evaluate(() => {
        window.dispatchEvent(
          new PageTransitionEvent("pageshow", { persisted: true }),
        );
      });
    }
    expect(writes).toEqual([]);
  } finally {
    releaseRefresh();
  }
  if (departure === "router") {
    await expect(
      page.getByRole("heading", { name: "Platform inference routes" }),
    ).toHaveCount(0);
    await openPlatform(page);
  }
  const revoke = page.getByRole("button", {
    name: `Revoke credential ${credential.label}`,
  });
  await expect(revoke).toBeEnabled();
  expect(writes).toEqual([]);

  await expect(page.getByRole("dialog")).toHaveCount(0);
  await revoke.click();
  await page
    .getByRole("dialog")
    .getByRole("button", { name: "Revoke credential" })
    .click();
  await expect(
    page.getByText("Only platform administrators can view inference routes."),
  ).toBeVisible();
  expect(writes).toEqual(["PUT"]);
};

test("leaving platform inference cancels a credential write waiting for token refresh", async ({
  page,
}) => {
  await checkCancelledCredentialWrite(page, "router");
});

test("restoring platform inference from the back/forward cache starts a fresh visit", async ({
  page,
}) => {
  await checkCancelledCredentialWrite(page, "pagehide");
});
