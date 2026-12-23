// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { resolve } from "node:path";
import { expect, type Page, test } from "@playwright/test";
import { createServer, type ViteDevServer } from "vite";

const fixture = "/e2e/participant-status.fixture.tsx";
const studyId = "51fb8aea-302b-4657-9cb2-200000000001";
const enrollmentId = "51fb8aea-302b-4657-9cb2-200000000002";
const nextEnrollmentId = "51fb8aea-302b-4657-9cb2-200000000003";

const collectionWindow = (
  state: string,
  extra: Record<string, unknown> = {},
) => ({
  sourceKind: "participant-app",
  profile: "https://example.test/StructureDefinition/heart-rate",
  requirement: "required",
  expectedFrom: "2027-06-01T00:00:00Z",
  state,
  refusedRecords: 0,
  ...extra,
});

const firstPage = {
  studyId,
  computedAt: "2027-06-15T12:00:00Z",
  nextAfter: enrollmentId,
  items: [
    {
      enrollmentId,
      currentRevision: 1,
      latestPublishedRevision: 2,
      state: "active",
      consent: {
        consentId: "51fb8aea-302b-4657-9cb2-200000000004",
        publicationId: "51fb8aea-302b-4657-9cb2-200000000005",
        acceptedAt: "2027-06-01T00:00:00Z",
      },
      tasks: {
        watermark: 42,
        computedThrough: "2027-06-15T12:00:00Z",
        assignedThrough: "2027-07-30T12:00:00Z",
        due: 5,
        completedDue: 2,
        completed: 3,
        completedOnTime: 2,
        completedLate: 1,
        missed: 2,
        open: 1,
        failed: 0,
        excused: 1,
        cancelled: 0,
        upcoming: 4,
      },
      collection: [
        collectionWindow("notExpected", { requirement: "optional" }),
        collectionWindow("noDataYet"),
        collectionWindow("delayed", { expectedUntil: "2027-06-10T00:00:00Z" }),
        collectionWindow("knownFailure", {
          sourceKind: "server-worker",
          sourceTypeIdentifier: "getmeas:1",
          failure: "providerDisconnected",
          acceptedThrough: "2027-06-05T00:00:00Z",
        }),
        collectionWindow("delivered", {
          lastDeliveryAt: "2027-06-14T08:00:00Z",
          refusedRecords: 2,
        }),
        collectionWindow("unknown"),
      ],
    },
  ],
};

const lastPage = {
  studyId,
  computedAt: "2027-06-15T12:01:00Z",
  items: [
    {
      enrollmentId: nextEnrollmentId,
      currentRevision: 2,
      latestPublishedRevision: 2,
      state: "withdrawn",
    },
  ],
};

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
      `node_modules/.vite-participant-status-${process.env.TEST_PARALLEL_INDEX ?? "0"}`,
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

const mountPanel = async (page: Page) => {
  const fixtureUrl = new URL("/participant-status", origin).href;
  const requests: URL[] = [];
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
  await page.route(
    new URL(`/api/v0/studies/${studyId}/participants?*`, origin).href,
    (route) => {
      const url = new URL(route.request().url());
      requests.push(url);
      return route.fulfill({
        headers: { "Cache-Control": "no-store" },
        json: url.searchParams.get("after") ? lastPage : firstPage,
      });
    },
  );
  await page.goto(fixtureUrl);
  return requests;
};

test("shows every collection window state and the task denominator", async ({
  page,
}) => {
  const requests = await mountPanel(page);
  await expect(page.getByRole("cell", { name: "2 of 5 due" })).toBeVisible();
  await page.getByLabel("Enrollment details").selectOption(enrollmentId);
  for (const text of [
    "Participant app, optional: Not expected",
    "Participant app, required: No data yet",
    "Participant app, required: Delayed",
    "Provider, required: Known failure, provider disconnected",
    "Participant app, required: Delivered",
    "Participant app, required: Unknown source",
    "2 records refused",
  ]) {
    await expect(page.getByText(text, { exact: true })).toBeVisible();
  }
  await expect(
    page.getByText(
      "Completed 2 of 5 due tasks. 2 missed, 0 failed and 1 open tasks count as due.",
    ),
  ).toBeVisible();
  await expect(
    page.getByText(/^2 completed on time, 1 late\. 4 upcoming/),
  ).toBeVisible();
  await expect(
    page.getByText(
      /task stream version 42\. Tasks are assigned through .+; later work is not counted yet\.$/,
    ),
  ).toBeVisible();
  expect(requests).toHaveLength(1);
  expect(requests[0].searchParams.get("limit")).toBe("10");
});

test("continues with the returned cursor and shows no details for a withdrawn enrollment", async ({
  page,
}) => {
  const requests = await mountPanel(page);
  await page.getByRole("button", { name: "Next page" }).click();
  await expect(page.getByRole("cell", { name: "Withdrawn" })).toBeVisible();
  expect(requests.at(-1)?.searchParams.get("after")).toBe(enrollmentId);
  await page.getByLabel("Enrollment details").selectOption(nextEnrollmentId);
  await expect(
    page.getByText("No collection status for this enrollment."),
  ).toBeVisible();
  await expect(page.getByText(/completed on time/)).toHaveCount(0);
  await page.getByRole("button", { name: "Previous page" }).click();
  await expect(page.getByRole("cell", { name: "2 of 5 due" })).toBeVisible();
});
