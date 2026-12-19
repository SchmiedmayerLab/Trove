// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

// The Keycloak sign-in page and the dashboard share their styles: the dashboard's sign-in page and
// its Grove components, rendered with the dashboard's stylesheet, set the expected computed styles of
// the sign-in page that the theme trove renders, in both appearances.
import { resolve } from "node:path";
import type { Locator, Page } from "@playwright/test";
import tailwindcss from "@tailwindcss/vite";
import { createServer, type ViteDevServer } from "vite";
import { expect, test } from "./fixtures";

const fixture = "/e2e/keycloak-theme.fixture.tsx";
const properties = [
  "font-family",
  "font-size",
  "font-weight",
  "line-height",
  "color",
  "background-color",
  "border-top-left-radius",
  "border-bottom-right-radius",
  "padding-top",
  "padding-right",
  "padding-bottom",
  "padding-left",
  "border-top-width",
  "border-top-style",
  "border-top-color",
  "box-shadow",
  "outline-style",
] as const;
// The password visibility button joins the field at its start, without a radius or border there.
const joinedButton = properties.filter(
  (name) => name !== "border-top-left-radius",
);
// Links in text are compared by their text.
const link = [
  "font-family",
  "font-size",
  "font-weight",
  "line-height",
  "color",
  "text-decoration-line",
] as const;
// The Keycloak page combines the app surface with the sign-in page's padding.
const surface = properties.filter((name) => !name.startsWith("padding"));

/** Transitions are not compared, and their intermediate values would make the comparison depend on timing. */
const withoutTransitions = (page: Page) =>
  page.addStyleTag({
    content: "*, *::before, *::after { transition: none !important; }",
  });

/** The computed styles of an element without focus, which a page can give a field on load. */
const styles = async (
  locator: Locator,
  names: readonly string[] = properties,
) => {
  await locator.page().evaluate(() => {
    if (document.activeElement instanceof HTMLElement)
      document.activeElement.blur();
  });
  return locator.evaluate(
    (element, names) => {
      const computed = getComputedStyle(element);
      return Object.fromEntries(
        names.map((name) => [name, computed.getPropertyValue(name)]),
      );
    },
    [...names],
  );
};

/** The focus ring after keyboard focus, which :focus-visible styles. */
const focusRing = async (page: Page, locator: Locator) => {
  // A key press makes browsers treat the next focus as keyboard focus.
  await page.keyboard.press("Shift");
  await locator.focus();
  await expect(locator).toBeFocused();
  return locator.evaluate((element) => {
    const computed = getComputedStyle(element);
    return {
      boxShadow: computed.boxShadow,
      outlineStyle: computed.outlineStyle,
    };
  });
};

let server: ViteDevServer | undefined;
let origin: string;

test.beforeAll(async () => {
  const root = resolve(import.meta.dirname, "..");
  server = await createServer({
    configFile: false,
    root,
    plugins: [tailwindcss()],
    // Its own dependency cache, so the dashboard's dev server does not re-optimize and reload.
    cacheDir: resolve(root, "node_modules/.vite-keycloak-theme"),
    resolve: { alias: { "@": resolve(root, "src") } },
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

for (const colorScheme of ["light", "dark"] as const) {
  test(`the Keycloak sign-in page has the dashboard's styles in the ${colorScheme} appearance`, async ({
    browser,
    baseURL,
  }) => {
    const reference = await browser.newPage({ colorScheme, baseURL });
    const components = await browser.newPage({ colorScheme });
    const keycloak = await browser.newPage({ colorScheme, baseURL });
    try {
      // The dashboard's own sign-in page and the Keycloak page it leads to.
      await reference.goto("/");
      const signIn = reference.getByRole("button", {
        name: "Sign into the dashboard",
      });
      // Authentication initializes after the document loads.
      await expect(signIn).toBeVisible({ timeout: 30_000 });
      await keycloak.goto("/");
      await keycloak
        .getByRole("button", { name: "Sign into the dashboard" })
        .click();
      await expect(keycloak.locator("#kc-form-login")).toBeVisible();
      // The pointer stays away from the measured elements, which have hover styles.
      await keycloak.mouse.move(0, 0);

      const fixtureUrl = new URL("/keycloak-theme", origin).href;
      await components.route(fixtureUrl, (route) =>
        route.fulfill({
          contentType: "text/html",
          body: `<!doctype html><html lang="en"><body><script type="module" src="${fixture}"></script></body></html>`,
        }),
      );
      await components.goto(fixtureUrl);
      await expect(
        components.getByRole("button", { name: "Sign in" }),
      ).toBeVisible();
      await Promise.all(
        [reference, components, keycloak].map((page) =>
          withoutTransitions(page),
        ),
      );

      expect
        .soft(await styles(keycloak.locator("main"), surface), "surface")
        .toEqual(await styles(reference.getByTestId("app-surface"), surface));
      expect
        .soft(await styles(keycloak.locator("h1")), "heading")
        .toEqual(await styles(reference.locator("h1")));
      expect
        .soft(await styles(keycloak.locator("#kc-login")), "primary button")
        .toEqual(
          await styles(components.getByRole("button", { name: "Sign in" })),
        );
      expect
        .soft(await styles(keycloak.locator("#username")), "text input")
        .toEqual(await styles(components.locator("#field")));
      expect
        .soft(await styles(keycloak.locator("label[for=username]")), "label")
        .toEqual(await styles(components.locator("label[for=field]")));
      expect
        .soft(
          await styles(
            keycloak.locator("button[data-password-toggle]"),
            joinedButton,
          ),
          "outline button",
        )
        .toEqual(
          await styles(
            components.getByRole("button", { name: "Show password" }),
            joinedButton,
          ),
        );
      // The researcher realm offers no password reset; the participant realm's sign-in page links to it.
      const participant = await browser.newPage({ colorScheme });
      const realm = new URL(keycloak.url());
      realm.pathname = realm.pathname.replace(
        /\/realms\/[^/]+\/.*$/,
        "/realms/trove/protocol/openid-connect/auth",
      );
      realm.search = new URLSearchParams({
        client_id: "trove-app",
        redirect_uri: "trove://callback",
        response_type: "code",
        scope: "openid",
      }).toString();
      await participant.goto(realm.href);
      await withoutTransitions(participant);
      const forgotPassword = participant.locator("#kc-forgot-password");
      await expect(forgotPassword).toBeVisible();
      const linkStyles = await styles(forgotPassword, link);
      await participant.close();
      expect
        .soft(linkStyles, "link")
        .toEqual(
          await styles(
            components.getByRole("link", { name: "Forgot password?" }),
            link,
          ),
        );
      for (const [name, theme, dashboard] of [
        [
          "input focus ring",
          keycloak.locator("#username"),
          components.locator("#field"),
        ],
        [
          "button focus ring",
          keycloak.locator("#kc-login"),
          components.getByRole("button", { name: "Sign in" }),
        ],
      ] as const) {
        const expected = await focusRing(components, dashboard);
        // Both sides without a ring would compare equal.
        expect(expected.boxShadow, name).not.toBe("none");
        expect.soft(await focusRing(keycloak, theme), name).toEqual(expected);
      }

      // A wrong password shows the error text below the fields.
      await keycloak.locator("#username").fill("nobody@example.com");
      await keycloak.locator("#password").fill("not-the-password");
      await keycloak.locator("#kc-login").click();
      await expect(keycloak.locator("#input-error")).toBeVisible();
      await withoutTransitions(keycloak);
      expect
        .soft(await styles(keycloak.locator("#input-error")), "error text")
        .toEqual(await styles(components.locator("[data-slot=error]")));
    } finally {
      await Promise.all([
        reference.close(),
        components.close(),
        keycloak.close(),
      ]);
    }
  });
}

test("the Keycloak sign-in page keeps 16px field text on touch screens", async ({
  browser,
  baseURL,
}) => {
  // iOS zooms into a focused field with smaller text.
  const page = await browser.newPage({ baseURL, hasTouch: true });
  try {
    await page.goto("/");
    const signIn = page.getByRole("button", {
      name: "Sign into the dashboard",
    });
    await expect(signIn).toBeVisible({ timeout: 30_000 });
    await signIn.click();
    await expect(page.locator("#username")).toBeVisible();
    expect(
      await page.evaluate(() => matchMedia("(pointer: coarse)").matches),
    ).toBe(true);
    await expect(page.locator("#username")).toHaveCSS("font-size", "16px");
  } finally {
    await page.close();
  }
});

test("the Keycloak sign-in fields stay above a phone's keyboard and take a tap", async ({
  browser,
  baseURL,
}) => {
  // An iPhone with its software keyboard open shows only the upper half of the page; a field below it
  // cannot be tapped, as in the participant app's sign-in sheet.
  const viewport = { width: 393, height: 852 };
  const page = await browser.newPage({ baseURL, viewport, hasTouch: true });
  try {
    await page.goto("/");
    const signIn = page.getByRole("button", {
      name: "Sign into the dashboard",
    });
    await expect(signIn).toBeVisible({ timeout: 30_000 });
    await signIn.click();
    for (const field of [
      page.locator("#username"),
      page.locator("#password"),
    ]) {
      const bottom = await field.evaluate(
        (element) => element.getBoundingClientRect().bottom,
      );
      expect(bottom).toBeLessThanOrEqual(viewport.height / 2);
      await field.tap();
      await expect(field).toBeFocused();
    }
  } finally {
    await page.close();
  }
});
