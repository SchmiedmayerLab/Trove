// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { resolve } from "node:path";
import { expect, type Page, test } from "@playwright/test";
import { createServer, type ViteDevServer } from "vite";

const fixture = "/e2e/credential-persistence.fixture.tsx";
const groupId = "41fb8aea-302b-4657-9cb2-100000000001";
const connectionId = "41fb8aea-302b-4657-9cb2-100000000002";
const credentialId = "41fb8aea-302b-4657-9cb2-100000000008";
const credentialRoute = {
  routeId: "fixture",
  routeGeneration: "4",
  evidenceSHA256: "a".repeat(64),
};
// Synthetic provider keys: one shorter than the eight bytes the API needs for a suffix, one longer.
const shortKey = "sK7#qZ1";
const longKey = "synthetic-provider-key-Wm4R";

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
      `node_modules/.vite-credential-persistence-${process.env.TEST_PARALLEL_INDEX ?? "0"}`,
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

const openFixture = async (page: Page, path: "/platform" | "/team") => {
  const fixtureUrl = new URL(path, origin).href;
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
      body: `<!doctype html><html lang="en"><head><title>Credentials</title></head><body><script type="module" src="${fixture}"></script></body></html>`,
    }),
  );
  return fixtureUrl;
};

/** Every place in the page that holds one of the secrets. */
const placesHolding = (page: Page, secrets: string[]) =>
  page.evaluate((secrets) => {
    const places: string[] = [];
    const holds = (text: string) =>
      secrets.some((secret) => text.includes(secret));
    if (holds(document.documentElement.outerHTML)) places.push("document");
    if (holds(document.body.innerText)) places.push("visible text");
    for (const control of document.querySelectorAll<
      HTMLInputElement | HTMLTextAreaElement
    >("input, textarea")) {
      if (holds(control.value)) places.push("control value");
    }
    for (const [name, storage] of [
      ["localStorage", localStorage],
      ["sessionStorage", sessionStorage],
    ] as const) {
      for (let index = 0; index < storage.length; index++) {
        const entry = storage.key(index) ?? "";
        if (holds(entry) || holds(storage.getItem(entry) ?? "")) {
          places.push(name);
        }
      }
    }
    const { fixtureQueryClient: client } = window as unknown as {
      fixtureQueryClient: {
        getQueryCache: () => {
          getAll: () => Array<{ queryKey: unknown; state: { data: unknown } }>;
        };
        getMutationCache: () => {
          getAll: () => Array<{ state: { variables: unknown; data: unknown } }>;
        };
      };
    };
    const queries = client
      .getQueryCache()
      .getAll()
      .map((query) => [query.queryKey, query.state.data]);
    if (holds(JSON.stringify(queries))) places.push("query cache");
    const mutations = client
      .getMutationCache()
      .getAll()
      .map((mutation) => [mutation.state.variables, mutation.state.data]);
    if (holds(JSON.stringify(mutations))) places.push("mutation cache");
    return places;
  }, secrets);

/** IndexedDB databases whose records hold one of the secrets. */
const databasesHolding = (page: Page, secrets: string[]) =>
  page.evaluate(async (secrets) => {
    const places: string[] = [];
    const holds = (text: string) =>
      secrets.some((secret) => text.includes(secret));
    for (const { name } of await indexedDB.databases()) {
      if (!name) continue;
      const database = await new Promise<IDBDatabase>((resolve, reject) => {
        const request = indexedDB.open(name);
        request.onsuccess = () => resolve(request.result);
        request.onerror = () => reject(new Error(String(request.error)));
      });
      for (const store of database.objectStoreNames) {
        const values = await new Promise<unknown[]>((resolve, reject) => {
          const request = database
            .transaction(store, "readonly")
            .objectStore(store)
            .getAll();
          request.onsuccess = () => resolve(request.result);
          request.onerror = () => reject(new Error(String(request.error)));
        });
        if (holds(JSON.stringify(values))) places.push(`IndexedDB ${name}`);
      }
      database.close();
    }
    return places;
  }, secrets);

/** Console messages and uncaught errors of the page, collected from before it loads. */
const watchConsole = (page: Page) => {
  const messages: string[] = [];
  page.on("console", (message) => messages.push(message.text()));
  page.on("pageerror", (error) =>
    messages.push(`${error.name}: ${error.message}`),
  );
  return messages;
};

/** None of the secrets remains in the page, browser storage, cookies or console. */
const expectSecretsGone = async (
  page: Page,
  secrets: string[],
  messages: string[],
) => {
  expect(await placesHolding(page, secrets)).toEqual([]);
  expect(await databasesHolding(page, secrets)).toEqual([]);
  const cookies = await page.context().cookies();
  expect(
    cookies.filter((cookie) =>
      secrets.some((secret) => cookie.value.includes(secret)),
    ),
  ).toEqual([]);
  expect(
    messages.filter((message) =>
      secrets.some((secret) => message.includes(secret)),
    ),
  ).toEqual([]);
};

const problem = (status: number) => ({
  status,
  contentType: "application/problem+json",
  json: { title: "Credential write failed", status },
});

const openPlatform = async (page: Page, writeStatus: 204 | 500) => {
  const fixtureUrl = await openFixture(page, "/platform");
  const platformPath = "/api/v0/platform/inference";
  let activeVersionId: string | undefined;
  const sent: string[] = [];
  await page.route(new URL(`${platformPath}/routes`, origin).href, (route) =>
    route.fulfill({
      json: {
        routes: [
          {
            ...credentialRoute,
            model: "Fixture",
            routeRevision: "fixture-revision",
            active: true,
          },
        ],
        defaultSettings: { revision: "41fb8aea-302b-4657-9cb2-100000000009" },
      },
    }),
  );
  await page.route(
    new URL(`${platformPath}/credentials?*`, origin).href,
    (route) =>
      route.fulfill({
        json: [
          {
            id: credentialId,
            label: "Fixture credential",
            route: credentialRoute,
            revoked: false,
            ...(activeVersionId && { activeVersionId }),
          },
        ],
      }),
  );
  await page.route(
    new URL(`${platformPath}/credentials/${credentialId}/versions/*`, origin)
      .href,
    (route) => {
      const request = route.request();
      const body = request.postDataJSON() as { credential: string };
      sent.push(body.credential);
      if (writeStatus !== 204) return route.fulfill(problem(writeStatus));
      activeVersionId = new URL(request.url()).pathname.split("/").at(-1);
      return route.fulfill({ status: 204 });
    },
  );
  const messages = watchConsole(page);
  await page.goto(fixtureUrl);
  return { sent, messages };
};

const openTeam = async (page: Page, writeStatus: 200 | 400, last4?: string) => {
  const fixtureUrl = await openFixture(page, "/team");
  const connection = new URL(
    `/api/v0/groups/${groupId}/inference-connections/${connectionId}`,
    origin,
  ).href;
  const version = "41fb8aea-302b-4657-9cb2-100000000003";
  const metadata = {
    connectionId,
    routeId: "fixture",
    routeGeneration: "4",
    evidenceSHA256: "a".repeat(64),
    status: "inactive",
    label: "Fixture connection",
  };
  const installedMetadata = {
    ...metadata,
    credentialVersion: version,
    ...(last4 && { last4 }),
  };
  let installed = false;
  const sent: string[] = [];
  await page.route(connection, (route) =>
    route.fulfill({ json: installed ? installedMetadata : metadata }),
  );
  await page.route(`${connection}/credential-selection?*`, (route) =>
    route.fulfill({
      json: {
        choices: [
          {
            id: "41fb8aea-302b-4657-9cb2-100000000006",
            versionId: "41fb8aea-302b-4657-9cb2-100000000007",
            label: "Platform grant",
          },
        ],
        supportsTeamOwnedCredential: true,
        ...(installed && {
          credentialSelectionId: "41fb8aea-302b-4657-9cb2-100000000005",
        }),
      },
    }),
  );
  await page.route(`${connection}/rotate-credential`, (route) => {
    const body = route.request().postDataJSON() as { credential: string };
    sent.push(body.credential);
    if (writeStatus !== 200) return route.fulfill(problem(writeStatus));
    installed = true;
    return route.fulfill({ json: installedMetadata });
  });
  const messages = watchConsole(page);
  await page.goto(fixtureUrl);
  return { sent, messages };
};

/** Fills the platform key and checks that the probe finds it while it is entered. */
const enterPlatformKey = async (page: Page, key: string) => {
  await page
    .getByRole("button", { name: "Add key for Fixture credential" })
    .click();
  const dialog = page.getByRole("dialog");
  await dialog.getByLabel("Provider API key").fill(key);
  expect(await placesHolding(page, [key])).toEqual(["control value"]);
  await dialog.getByRole("button", { name: "Add provider key" }).click();
};

const enterTeamKey = async (page: Page, key: string) => {
  const input = page.getByLabel("Team-owned API key");
  await input.fill(key);
  expect(await placesHolding(page, [key])).toEqual(["control value"]);
  await page.getByRole("button", { name: "Install API key" }).click();
  await expect(input).toHaveValue("");
};

for (const key of [shortKey, longKey]) {
  test(`keeps a saved ${key.length}-byte platform provider key out of the page, browser storage and console`, async ({
    page,
  }) => {
    const { sent, messages } = await openPlatform(page, 204);
    await enterPlatformKey(page, key);
    await expect(page.getByRole("dialog")).toHaveCount(0);
    await expect(page.getByText("This version is active.")).toBeVisible();
    expect(sent).toEqual([key]);
    await expectSecretsGone(page, [key], messages);
  });

  test(`keeps a saved ${key.length}-byte team key out of the page, browser storage and console`, async ({
    page,
  }) => {
    const { sent, messages } = await openTeam(page, 200);
    await enterTeamKey(page, key);
    await expect(page.getByText("Team-owned API key installed.")).toBeVisible();
    expect(sent).toEqual([key]);
    await expectSecretsGone(page, [key], messages);
  });
}

test("does not display the suffix the API returns for a saved team key", async ({
  page,
}) => {
  const last4 = longKey.slice(-4);
  const { sent, messages } = await openTeam(page, 200, last4);
  await enterTeamKey(page, longKey);
  await expect(page.getByText("Team-owned API key installed.")).toBeVisible();
  expect(sent).toEqual([longKey]);
  await expectSecretsGone(page, [longKey, last4], messages);
});

test("keeps a platform provider key out of the page and console when saving fails", async ({
  page,
}) => {
  const { sent, messages } = await openPlatform(page, 500);
  await enterPlatformKey(page, longKey);
  await expect(page.getByRole("dialog")).toHaveCount(0);
  await expect(
    page.getByText(
      "The inventory does not show this version as active or pending.",
    ),
  ).toBeVisible();
  expect(sent).toEqual([longKey]);
  await expectSecretsGone(page, [longKey], messages);
});

test("keeps a team key out of the page and console when saving fails", async ({
  page,
}) => {
  const { sent, messages } = await openTeam(page, 400);
  await enterTeamKey(page, longKey);
  await expect(
    page.getByText(
      "Could not confirm the key was saved. Review the connection before retrying with the same key.",
    ),
  ).toBeVisible();
  expect(sent).toEqual([longKey]);
  await expectSecretsGone(page, [longKey], messages);
});
