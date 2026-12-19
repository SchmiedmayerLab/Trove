// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { expect, signInResearcher, test } from "./fixtures";
import { platformAdministrator, uniqueName } from "./team-fixture";

test.describe("platform teams", () => {
  test("creates a team, renames it and invites its first administrator", async ({
    page,
  }) => {
    const name = uniqueName("Created Lab");
    const renamed = uniqueName("Renamed Lab");
    // An identity nobody signs in with, so no other test accepts the invitation.
    const firstAdministrator = `${uniqueName("first-admin").replace(" ", "-")}@example.com`;
    await signInResearcher(page, platformAdministrator);
    await page.getByRole("button", { name: "User menu" }).click();
    await page.getByRole("menuitem", { name: "Platform teams" }).click();
    await expect(
      page.getByRole("heading", { name: "Platform teams" }),
    ).toBeVisible();

    await page.getByRole("button", { name: "Create team" }).click();
    const create = page.getByRole("dialog", { name: "Create team" });
    await create.getByLabel("Name").fill(name);
    await create.getByRole("button", { name: "Create team" }).click();
    await expect(page.getByRole("heading", { name })).toBeVisible();
    await expect(page.getByText("The team has no members.")).toBeVisible();

    await page.getByLabel("Name", { exact: true }).fill(renamed);
    await page.getByRole("button", { name: "Save" }).click();
    await expect(page.getByRole("status").first()).toHaveText(
      "Team settings saved.",
    );
    await expect(page.getByRole("heading", { name: renamed })).toBeVisible();

    await page.getByRole("button", { name: "Invite", exact: true }).click();
    const invite = page.getByRole("dialog");
    await invite.getByLabel("Email address").fill(firstAdministrator);
    await invite.getByRole("radio", { name: "Administrator" }).check();
    await invite.getByRole("button", { name: "Invite", exact: true }).click();
    await expect(invite.getByText(/^Sign in at /)).toContainText(
      `to join ${renamed} as an administrator.`,
    );
    await invite.getByRole("button", { name: "Done" }).click();
    await expect(
      page.getByRole("listitem").filter({ hasText: firstAdministrator }),
    ).toContainText("Administrator, expires");

    await page.getByRole("link", { name: "Platform teams" }).click();
    await expect(page.getByRole("link", { name: renamed })).toBeVisible();
  });
});
