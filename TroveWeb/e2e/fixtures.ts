//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { createHash } from "node:crypto";
import { mkdir, writeFile } from "node:fs/promises";
import { expect, test as base, type Page } from "@playwright/test";

const OUTPUT_DIRECTORY = ".nyc_output";

interface Fixtures {
  researcherPage: Page;
}

export const signInResearcher = async (page: Page) => {
  const password = process.env.KEYCLOAK_DEV_PASSWORD;
  if (!password) {
    throw new Error(
      "KEYCLOAK_DEV_PASSWORD is required for authenticated end-to-end tests",
    );
  }

  await page.goto("/");
  const applicationOrigin = new URL(page.url()).origin;
  await page.getByRole("button", { name: "Sign into the dashboard" }).click();
  const username = process.env.KEYCLOAK_DEV_USER ?? "leland@example.com";
  const usernameField = page.locator("#username");
  const passwordField = page.locator("#password");
  const hasCredentials = async () =>
    (await usernameField.inputValue()) === username &&
    (await passwordField.inputValue()) === password;
  // Confirm that both fields retain the test input before submitting the form.
  for (let attempt = 0; attempt < 2; attempt += 1) {
    await usernameField.focus();
    await usernameField.fill(username);
    await passwordField.focus();
    await passwordField.fill(password);
    if (await hasCredentials()) break;
  }
  if (!(await hasCredentials())) {
    // Clear both fields directly because focus may still be incorrect.
    await page
      .locator("input:is(#username, #password)")
      .evaluateAll((fields) => {
        for (const field of fields) {
          if (field instanceof HTMLInputElement) field.value = "";
        }
      });
    throw new Error("Keycloak fields did not retain the test input.");
  }
  await page.locator("#kc-login").click();
  await page.waitForURL((url) => url.origin === applicationOrigin);
};

export const openNewStudyDialog = async (page: Page) => {
  const firstStudyButton = page.getByRole("button", { name: "Create study" });
  const studySelector = page.locator("[data-element='header-selector']").nth(1);
  await expect(firstStudyButton.or(studySelector)).toBeVisible();
  if (await firstStudyButton.isVisible()) {
    await firstStudyButton.click();
    return;
  }

  await studySelector.click();
  await page.getByText("Add study", { exact: true }).click();
};

/**
 * Writes the counters the instrumented bundle accumulated during a test, for `nyc` to merge.
 * Without `COVERAGE=true` the application is not instrumented and this does nothing, so the
 * same specs run either way.
 */
export const test = base.extend<Fixtures>({
  page: async ({ page }, runTest, testInfo) => {
    await runTest(page);

    if (process.env.COVERAGE !== "true") {
      return;
    }

    const coverage = await page
      .evaluate(() => (window as { __coverage__?: unknown }).__coverage__)
      .catch(() => undefined);
    if (!coverage) {
      return;
    }

    await mkdir(OUTPUT_DIRECTORY, { recursive: true });
    const name = createHash("sha256")
      .update(`${testInfo.titlePath.join(" ")}${testInfo.repeatEachIndex}`)
      .digest("hex")
      .slice(0, 16);
    await writeFile(
      `${OUTPUT_DIRECTORY}/playwright-${name}.json`,
      JSON.stringify(coverage),
    );
  },
  researcherPage: async ({ page }, runTest) => {
    await signInResearcher(page);
    await runTest(page);
  },
});

export { expect } from "@playwright/test";
