// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { z } from "zod";
import type {
  Person,
  TeamInvitationCandidates,
  TeamInvitationIdentity,
  TeamInvitationPolicy,
} from "../src/lib/api/generated/types.gen";
import { expect, signInResearcher, test } from "./fixtures";
import {
  createStudy,
  createTeam as createEmptyTeam,
  createTeamWithMembers,
  invite,
  inviteeFor,
  member,
  platformAdministrator,
  rejoinAsAdministrator,
  removeMembership,
  revokeInvitation,
  teamAdministrator,
  uniqueName,
} from "./team-fixture";

const isAcceptance = (url: string, method: string) =>
  method === "POST" &&
  new URL(url).pathname.endsWith("/team-invitations/accept");

test.describe("team administration", () => {
  // The member account also serves as the platform administrator; removing its memberships after each test
  // keeps its team list from growing with every run. The last administrator of a team cannot be removed, so
  // jane@example.com keeps the teams, which no other spec reads.
  const teamsWithMember: string[] = [];
  const createTeamWithMember = async (prefix: string) => {
    const team = await createTeamWithMembers(prefix);
    teamsWithMember.push(team.id);
    return team;
  };
  test.afterEach(async () => {
    for (const groupId of teamsWithMember.splice(0))
      await removeMembership(groupId, member);
  });

  test("accepts a pending invitation at sign-in", async ({
    page,
  }, testInfo) => {
    const invitee = inviteeFor(testInfo.project.name);
    const team = await createEmptyTeam(uniqueName("Invited Lab"));
    const invitation = await invite(
      platformAdministrator,
      team.id,
      invitee,
      "researcher",
    );
    let acceptances = 0;
    page.on("request", (request) => {
      if (isAcceptance(request.url(), request.method())) acceptances += 1;
    });
    const acceptance = page.waitForResponse((response) =>
      isAcceptance(response.url(), response.request().method()),
    );

    try {
      await signInResearcher(page, invitee);
      const response = await acceptance;
      expect(response.status()).toBe(200);
      const { accepted } = z
        .object({ accepted: z.array(z.object({ groupId: z.string() })) })
        .parse(await response.json());
      // A retry after a failed attempt also accepts nothing left over: the attempt revoked its invitation.
      expect(accepted.map(({ groupId }) => groupId)).toContain(team.id);
      await expect(page.getByText(`${team.name} as a member`)).toBeVisible();
      expect(acceptances).toBe(1);

      await page.goto(`/${team.id}`);
      await expect(page.getByText(team.name).first()).toBeVisible();
      await expect(
        page.getByText("An administrator of the team creates"),
      ).toBeVisible();
    } finally {
      // The invitee starts every run without a team or a pending invitation.
      await revokeInvitation(team.id, invitation.id);
      await removeMembership(team.id, invitee);
    }
  });

  test("lists members, changes a role and keeps the last administrator", async ({
    page,
  }) => {
    const team = await createTeamWithMember("Members Lab");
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
    const team = await createTeamWithMember("Invitations Lab");
    const identity = `${uniqueName("invitee").replace(" ", "-")}@example.com`;
    await signInResearcher(page, teamAdministrator);
    await page.goto(`/${team.id}/settings/members`);

    await page.getByRole("button", { name: "Invite", exact: true }).click();
    const dialog = page.getByRole("dialog");
    // Escape closes the open suggestion list first and the dialog only with a second press.
    await dialog.getByLabel("Email address").pressSequentially("admin");
    const suggestions = dialog.getByRole("listbox", {
      name: "Suggested people",
    });
    await expect(suggestions.getByRole("option").first()).toBeVisible();
    await page.keyboard.press("Escape");
    await expect(suggestions).toBeHidden();
    await expect(dialog).toBeVisible();
    await page.keyboard.press("Escape");
    await expect(dialog).toBeHidden();

    await page.getByRole("button", { name: "Invite", exact: true }).click();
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

  test("suggests people from the directory and warns about unknown accounts", async ({
    page,
  }) => {
    const team = await createTeamWithMember("Directory Lab");
    const person = {
      identity: "directory-avery",
      displayName: "Avery Example",
      email: "avery.example@example.com",
    } satisfies Person;
    const unknown = "unlisted-account";
    await signInResearcher(page, teamAdministrator);

    // The browser uses the real team and administrator session. Only the directory-facing reads are simulated.
    await page.route("**/api/v0/team-invitations/policy", (route) => {
      if (route.request().method() !== "GET") return route.fallback();
      return route.fulfill({
        json: {
          identityKind: "account",
          allowedDomains: ["example.com"],
          directory: true,
        } satisfies TeamInvitationPolicy,
      });
    });
    await page.route(
      `**/api/v0/groups/${team.id}/invitation-candidates?*`,
      (route) => {
        if (route.request().method() !== "GET") return route.fallback();
        const query = new URL(route.request().url()).searchParams.get("query");
        return route.fulfill({
          json: {
            people: query === "avery" ? [person] : [],
            directory: "available",
          } satisfies TeamInvitationCandidates,
        });
      },
    );
    await page.route(
      `**/api/v0/groups/${team.id}/invitation-identity?*`,
      (route) => {
        if (route.request().method() !== "GET") return route.fallback();
        const identity = new URL(route.request().url()).searchParams.get(
          "identity",
        );
        if (identity !== person.identity && identity !== unknown)
          return route.fallback();
        return route.fulfill({
          json: (identity === person.identity ?
            { identity, known: true, person }
          : { identity, known: false }) satisfies TeamInvitationIdentity,
        });
      },
    );

    await page.goto(`/${team.id}/settings/members`);
    await page.getByRole("button", { name: "Invite", exact: true }).click();
    const dialog = page.getByRole("dialog", { name: `Invite to ${team.name}` });
    const account = dialog.getByRole("combobox", { name: "Account name" });
    await account.fill("Avery");

    const suggestions = dialog.getByRole("listbox", {
      name: "Suggested people",
    });
    const candidate = suggestions.getByRole("option", {
      name: `${person.displayName}, ${person.identity}, ${person.email}`,
      exact: true,
    });
    await expect(candidate).toBeVisible();
    await expect(candidate).toContainText(person.displayName);
    await expect(candidate).toContainText(person.identity);
    await expect(candidate).toContainText(person.email);
    await account.press("ArrowDown");
    await expect(candidate).toHaveAttribute("aria-selected", "true");
    await account.press("Enter");
    await expect(account).toHaveValue(person.identity);
    await expect(suggestions).toBeHidden();
    const knownMessage = `Found in the directory: ${person.displayName}.`;
    await expect(dialog.getByText(knownMessage, { exact: true })).toBeVisible();
    await expect(account).toHaveAccessibleDescription(knownMessage);

    await account.fill(unknown);
    await account.press("Tab");
    const warning =
      "Not found in the directory. Check the spelling before you send the invitation.";
    await expect(dialog.getByText(warning, { exact: true })).toBeVisible();
    await expect(account).toHaveAccessibleDescription(warning);
    await expect(account).toHaveValue(unknown);
    await expect(account).toHaveAttribute("aria-invalid", "false");
    await expect(
      dialog.getByRole("button", { name: "Invite", exact: true }),
    ).toBeEnabled();
    // The warning is advisory; leave the invitation unsent so the fixture's memberships are the only changes.
    await dialog.getByRole("button", { name: "Cancel" }).click();
    await expect(dialog).toBeHidden();
  });

  test("leaves the team pages after removing oneself", async ({ page }) => {
    const team = await createTeamWithMember("Leaving Lab");
    await signInResearcher(page, teamAdministrator);
    await page.goto(`/${team.id}/settings/members`);
    try {
      // With a second administrator the team administrator may remove themselves.
      await page.getByLabel(`Role of ${member}`).selectOption("admin");
      await expect(page.getByRole("status").first()).toContainText(
        `${member} is now an administrator.`,
      );
      await page
        .getByRole("button", { name: `Remove ${teamAdministrator}` })
        .click();
      const dialog = page.getByRole("dialog", { name: "Remove member" });
      await expect(dialog).toContainText(`You lose access to ${team.name}`);
      await dialog.getByRole("button", { name: "Remove" }).click();
      await expect(page).not.toHaveURL(new RegExp(team.id, "i"));
      await expect(
        page.getByRole("heading", { name: "Team members" }),
      ).toHaveCount(0);
      await expect(
        page.getByRole("button", { name: "User menu" }),
      ).toBeVisible();
    } finally {
      // Restore an administrator other than the member, so the member's membership can be removed.
      await rejoinAsAdministrator(team.id, teamAdministrator);
    }
  });

  test("grants and revokes study access", async ({ page }) => {
    const team = await createTeamWithMember("Access Lab");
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

  test("offers no research assistance without an inference provider", async ({
    page,
  }) => {
    // The stack has no inference configuration, as a deployment with research assistance disabled.
    const team = await createTeamWithMember("Assistance Lab");
    await signInResearcher(page, teamAdministrator);
    const routes = page.waitForResponse(
      (response) =>
        response.request().method() === "GET" &&
        new URL(response.url()).pathname.endsWith(
          `/groups/${team.id}/inference-routes`,
        ),
    );
    await page.goto(`/${team.id}/settings/inference`);
    // The server's answer without a provider; the page shows other failures with the same text.
    expect((await routes).status()).toBe(503);
    await expect(page.getByRole("alert")).toHaveText(
      "Could not load available inference routes.",
    );
    await expect(page.getByLabel("Inference route")).toHaveCount(0);
    await expect(
      page.getByRole("button", { name: "Create connection" }),
    ).toHaveCount(0);
  });
});
