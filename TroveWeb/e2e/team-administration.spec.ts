// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { z } from "zod";
import { expect, signInResearcher, test } from "./fixtures";
import {
  createStudy,
  createTeam,
  createTeamWithMembers,
  invite,
  platformAdministrator,
  member,
  teamAdministrator,
  uniqueName,
} from "./team-fixture";

const isAcceptance = (url: string, method: string) =>
  method === "POST" &&
  new URL(url).pathname.endsWith("/team-invitations/accept");

test.describe("team administration", () => {
  test("accepts a pending invitation at sign-in", async ({ page }) => {
    const team = await createTeam(uniqueName("Invited Lab"));
    await invite(
      platformAdministrator,
      team.id,
      teamAdministrator,
      "researcher",
    );
    let acceptances = 0;
    page.on("request", (request) => {
      if (isAcceptance(request.url(), request.method())) acceptances += 1;
    });
    const acceptance = page.waitForResponse((response) =>
      isAcceptance(response.url(), response.request().method()),
    );

    await signInResearcher(page, teamAdministrator);
    const response = await acceptance;
    expect(response.status()).toBe(200);
    const { accepted } = z
      .object({ accepted: z.array(z.object({ groupId: z.string() })) })
      .parse(await response.json());
    // Another browser project may sign in as the same person and accept this invitation first.
    if (accepted.some(({ groupId }) => groupId === team.id))
      await expect(page.getByText(`${team.name} as a member`)).toBeVisible();
    expect(acceptances).toBe(1);

    await page.goto(`/${team.id}`);
    await expect(page.getByText(team.name).first()).toBeVisible();
    await expect(
      page.getByText("An administrator of the team creates"),
    ).toBeVisible();
  });

  test("lists members, changes a role and keeps the last administrator", async ({
    page,
  }) => {
    const team = await createTeamWithMembers("Members Lab");
    await signInResearcher(page, teamAdministrator);
    await page.goto(`/${team.id}/settings/members`);
    await expect(
      page.getByRole("heading", { name: "Team members" }),
    ).toBeVisible();
    // The members card comes first; the invitations card has a result region of its own.
    const membersStatus = page.getByRole("status").first();

    const memberRole = page.getByLabel(`Role of ${member}`);
    await expect(memberRole).toHaveValue("researcher");
    await expect(page.getByLabel(`Role of ${teamAdministrator}`)).toHaveValue(
      "admin",
    );
    await memberRole.selectOption({ label: "Administrator" });
    await expect(membersStatus).toContainText(
      `${member} is now an administrator.`,
    );
    await page.reload();
    await expect(page.getByLabel(`Role of ${member}`)).toHaveValue("admin");
    await page.getByLabel(`Role of ${member}`).selectOption("researcher");
    await expect(membersStatus).toContainText(`${member} is now a member.`);

    // The only administrator cannot remove themselves; the server's rule is shown in the dialog.
    // The keyboard opens it, so focus returns to the button also where a click does not focus buttons.
    await page
      .getByRole("button", { name: `Remove ${teamAdministrator}` })
      .press("Enter");
    const dialog = page.getByRole("dialog", { name: "Remove member" });
    await dialog.getByRole("button", { name: "Remove" }).click();
    await expect(dialog.getByRole("alert")).toHaveText(
      "A team keeps at least one administrator.",
    );
    await dialog.getByRole("button", { name: "Cancel" }).click();
    await expect(dialog).toBeHidden();
    await expect(
      page.getByRole("button", { name: `Remove ${teamAdministrator}` }),
    ).toBeFocused();

    await page.getByRole("button", { name: `Remove ${member}` }).press("Enter");
    await dialog.getByRole("button", { name: "Remove" }).click();
    await expect(membersStatus).toContainText(
      `${member} was removed from the team.`,
    );
    // The removed row's button is gone, so focus moves to the result.
    await expect(membersStatus).toBeFocused();
    await expect(page.getByLabel(`Role of ${member}`)).toHaveCount(0);
  });

  test("invites a person and revokes the invitation", async ({ page }) => {
    const team = await createTeamWithMembers("Invitations Lab");
    const identity = `${uniqueName("invitee").replace(" ", "-")}@example.com`;
    await signInResearcher(page, teamAdministrator);
    await page.goto(`/${team.id}/settings/members`);

    await page.getByRole("button", { name: "Invite", exact: true }).click();
    const dialog = page.getByRole("dialog");
    await dialog.getByLabel("Email address").fill("someone@elsewhere.org");
    await dialog.getByRole("button", { name: "Invite", exact: true }).click();
    await expect(dialog.getByRole("alert")).toHaveText(
      "Invite an address in example.com.",
    );
    await dialog.getByLabel("Email address").fill(identity);
    await dialog.getByRole("radio", { name: "Administrator" }).check();
    await dialog.getByLabel("Expires after").selectOption("7");
    await dialog.getByRole("button", { name: "Invite", exact: true }).click();
    await expect(
      dialog.getByRole("heading", { name: "Invitation created" }),
    ).toBeVisible();
    // Focus moves to the text to pass on, so assistive technology reads it.
    await expect(dialog.getByText(/^Sign in at /)).toBeFocused();
    await expect(dialog.getByText(/^Sign in at /)).toContainText(
      `with the email address ${identity} before`,
    );
    await expect(dialog.getByText(/^Sign in at /)).toContainText(
      `to join ${team.name} as an administrator.`,
    );
    await dialog.getByRole("button", { name: "Done" }).click();

    const row = page.getByRole("listitem").filter({ hasText: identity });
    await expect(row).toContainText("Administrator, expires");
    await row.getByRole("button", { name: "Revoke" }).click();
    await page
      .getByRole("dialog", { name: "Revoke invitation" })
      .getByRole("button", { name: "Revoke" })
      .click();
    await expect(page.getByRole("status").last()).toContainText(
      `The invitation for ${identity} was revoked.`,
    );
    await expect(row).toHaveCount(0);
  });

  test("grants and revokes study access", async ({ page }) => {
    const team = await createTeamWithMembers("Access Lab");
    const study = uniqueName("Sleep study");
    await createStudy(team.id, study);
    await signInResearcher(page, teamAdministrator);
    await page.goto(`/${team.id}/settings/access`);
    await expect(page.getByLabel("Study", { exact: true })).toContainText(
      study,
    );

    const memberAccess = page.getByRole("group", { name: member });
    const dataReader = memberAccess.getByRole("checkbox", {
      name: "Data reader",
    });
    await expect(dataReader).not.toBeChecked();
    await dataReader.click();
    await expect(page.getByRole("status")).toContainText(
      `${member} is data reader of ${study}.`,
    );
    await page.reload();
    await expect(dataReader).toBeChecked();
    await dataReader.click();
    await expect(page.getByRole("status")).toContainText(
      `${member} is no longer data reader of ${study}.`,
    );
    await page.reload();
    await expect(dataReader).not.toBeChecked();
  });
});
