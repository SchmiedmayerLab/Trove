// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import type { Locator, Page } from "@playwright/test";
import { expect, signInResearcher, test } from "./fixtures";
import {
  createStudy,
  createTeamWithMembers,
  invite,
  member,
  platformAdministrator,
  removeMembership,
  teamAdministrator,
  uniqueName,
} from "./team-fixture";

// The interface text is English in every locale; dates and numbers follow the locale of the browser.
test.use({ locale: "ar-EG" });

const layouts = [
  { width: 390, height: 844, textScale: 1 },
  { width: 390, height: 844, textScale: 2 },
  // A phone held sideways, where the dialogs have to scroll.
  { width: 844, height: 390, textScale: 2 },
].flatMap((layout) =>
  (["ltr", "rtl"] as const).map((direction) => ({ ...layout, direction })),
);

/** An address without a place to break the line, which a narrow page still has to fit. */
const uniqueAddress = () =>
  `${uniqueName("cardiology.invitee").replace(" ", ".")}@example.com`;

type Layout = (typeof layouts)[number];

const describeLayout = ({ width, textScale, direction }: Layout) =>
  `${width} px wide, text at ${textScale * 100}%, ${direction}`;

const applyLayout = async (page: Page, layout: Layout) => {
  await page.setViewportSize({ width: layout.width, height: layout.height });
  await page.evaluate(({ direction, textScale }) => {
    document.documentElement.dir = direction;
    document.documentElement.style.fontSize = `${textScale * 100}%`;
  }, layout);
};

/** What does not fit the width of the viewport or of its own place, or covers another control. */
const layoutProblems = (scope: Locator) =>
  scope.evaluate((root) => {
    const width = document.documentElement.clientWidth;
    const describe = (element: Element) =>
      `${element.tagName.toLowerCase()} "${(element.getAttribute("aria-label") ?? element.textContent).trim().slice(0, 60)}"`;
    const visible = (selector: string) =>
      [...root.querySelectorAll(selector)].filter((element) => {
        const { width, height } = element.getBoundingClientRect();
        // Text for screen readers only is one pixel large, and hidden inputs back the styled controls.
        return (
          width > 1 && height > 1 && !element.closest('[aria-hidden="true"]')
        );
      });
    const problems: string[] = [];
    const pageWidth = document.documentElement.scrollWidth;
    if (pageWidth > width)
      problems.push(`The page is ${pageWidth} px wide in ${width} px.`);
    for (const element of visible(
      "h1, h2, p, li, a, button, input, select, label, legend, dt, dd, [dir=auto]",
    )) {
      const { left, right } = element.getBoundingClientRect();
      if (left < -1 || right > width + 1)
        problems.push(`${describe(element)} leaves the viewport.`);
      // Inline elements have no width of their own, and form fields scroll their text.
      if (
        element.clientWidth > 0 &&
        !element.matches("input, select") &&
        element.scrollWidth > element.clientWidth + 1
      )
        problems.push(`${describe(element)} is wider than its place.`);
    }
    const controls = visible("a, button, input, select");
    for (const [index, first] of controls.entries()) {
      const a = first.getBoundingClientRect();
      for (const second of controls.slice(index + 1)) {
        const b = second.getBoundingClientRect();
        if (
          Math.min(a.right, b.right) - Math.max(a.left, b.left) > 1 &&
          Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top) > 1
        )
          problems.push(`${describe(first)} covers ${describe(second)}.`);
      }
    }
    return problems;
  });

const textSize = (locator: Locator) =>
  locator.evaluate((element) => parseFloat(getComputedStyle(element).fontSize));

/** A control that a layout hides, or that no scrolling brings into view, fails here. */
const expectReachable = async (controls: Locator[]) => {
  for (const control of controls) {
    await expect(control).toBeVisible();
    await control.scrollIntoViewIfNeeded();
    await expect(control).toBeInViewport({ ratio: 0.99 });
  }
};

/** Checks an open team page and its controls in every layout, and restores the layout of the browser project. */
const checkPage = async (page: Page, title: string, controls: Locator[]) => {
  const heading = page.getByRole("heading", { level: 1, name: title });
  await expect(heading).toBeVisible();
  const content = page.locator("main").filter({ has: heading });
  const back = page
    .locator("header")
    .filter({ has: page.getByRole("button", { name: "User menu" }) })
    .getByRole("link");
  const menu = page.getByRole("button", { name: "User menu" });
  const initialSize = page.viewportSize();
  const initialTextSize = await textSize(heading);
  for (const layout of layouts)
    await test.step(`${title}, ${describeLayout(layout)}`, async () => {
      await applyLayout(page, layout);
      // Every text size of the pages is relative, so the browser's text size applies.
      expect(await textSize(heading)).toBeCloseTo(
        initialTextSize * layout.textScale,
      );
      await expect.poll(() => layoutProblems(content)).toEqual([]);
      await expectReachable([back, menu, ...controls]);
      const [backBox, menuBox] = [
        await back.boundingBox(),
        await menu.boundingBox(),
      ];
      if (!backBox || !menuBox) throw new Error("page header not found");
      expect(backBox.x < menuBox.x).toBe(layout.direction === "ltr");
    });
  if (initialSize)
    await applyLayout(page, {
      ...initialSize,
      textScale: 1,
      direction: "ltr",
    });
};

/** Checks the open dialog and its controls in every layout, and restores the layout of the browser project. */
const checkDialog = async (
  page: Page,
  name: string,
  controls: (dialog: Locator) => Locator[],
) => {
  const dialog = page.getByRole("dialog", { name });
  await expect(dialog).toBeVisible();
  await dialog.evaluate((element) =>
    Promise.all(element.getAnimations().map(({ finished }) => finished)),
  );
  const initialSize = page.viewportSize();
  for (const layout of layouts)
    await test.step(`${name}, ${describeLayout(layout)}`, async () => {
      await applyLayout(page, layout);
      await expect.poll(() => layoutProblems(dialog)).toEqual([]);
      await expectReachable([
        dialog.getByRole("heading", { name }),
        ...controls(dialog),
        dialog.getByRole("button", { name: "Close" }),
      ]);
    });
  if (initialSize)
    await applyLayout(page, {
      ...initialSize,
      textScale: 1,
      direction: "ltr",
    });
};

const button = (scope: Page | Locator, name: string) =>
  scope.getByRole("button", { name, exact: true });

/** The controls that manage the members and invitations of a team. */
const memberControls = (page: Page, invitee: string) => [
  page.getByLabel(`Role of ${member}`),
  button(page, `Remove ${member}`),
  button(page, "Invite"),
  button(page, `Revoke the invitation for ${invitee}`),
];

const settingsControls = (page: Page) => [
  page.getByLabel("Name", { exact: true }),
  page.getByRole("button", { name: /^Icon/ }),
  button(page, "Save"),
];

test.describe("team page layout", () => {
  const teams: string[] = [];
  const createTeam = async () => {
    const team = await createTeamWithMembers("Layout Lab");
    teams.push(team.id);
    // An identity nobody signs in with, so no other test accepts the invitation.
    const invitee = uniqueAddress();
    await invite(teamAdministrator, team.id, invitee, "researcher");
    return { ...team, invitee };
  };
  test.afterEach(async () => {
    for (const groupId of teams.splice(0))
      await removeMembership(groupId, member);
  });

  test("fits members and invitations to phones, enlarged text and right-to-left layout", async ({
    page,
  }) => {
    test.slow();
    const team = await createTeam();
    await signInResearcher(page, teamAdministrator);

    await page.goto(`/${team.id}/settings/members`);
    await expect(page.getByLabel(`Role of ${member}`)).toBeVisible();
    const invitation = page
      .getByRole("listitem")
      .filter({ hasText: team.invitee });
    // The expiry is written in the language of the locale. Its digits differ between browsers.
    await expect(invitation.locator("time")).toHaveText(/\p{Script=Arabic}/u);
    await checkPage(page, "Team members", memberControls(page, team.invitee));

    await button(page, `Revoke the invitation for ${team.invitee}`).click();
    await checkDialog(page, "Revoke invitation", (dialog) => [
      button(dialog, "Cancel"),
      button(dialog, "Revoke"),
    ]);
    await page.keyboard.press("Escape");
    await button(page, "Invite").click();
    await checkDialog(page, `Invite to ${team.name}`, (dialog) => [
      dialog.getByLabel("Email address"),
      dialog.getByRole("radio", { name: "Member" }),
      dialog.getByRole("radio", { name: "Administrator" }),
      dialog.getByLabel("Expires after"),
      button(dialog, "Cancel"),
      button(dialog, "Invite"),
    ]);
    const dialog = page.getByRole("dialog");
    await dialog.getByLabel("Email address").fill(uniqueAddress());
    await button(dialog, "Invite").click();
    await checkDialog(page, "Invitation created", (created) => [
      button(created, "Copy text"),
      button(created, "Done"),
    ]);
  });

  test("fits study access and team settings to phones, enlarged text and right-to-left layout", async ({
    page,
  }) => {
    test.slow();
    const team = await createTeam();
    await createStudy(
      team.id,
      uniqueName(
        "Long-term observation of sleep, activity and cardiovascular health after hospital discharge",
      ),
    );
    await signInResearcher(page, teamAdministrator);

    await page.goto(`/${team.id}/settings/access`);
    const grants = page.getByRole("group", { name: member });
    await expect(grants).toBeVisible();
    await checkPage(page, "Study access", [
      page.getByLabel("Study", { exact: true }),
      ...[
        "Data reader",
        "Data exporter",
        "Audit reader",
        "Study editor",
        "Principal investigator",
      ].map((name) => grants.getByRole("checkbox", { name })),
    ]);

    await page.goto(`/${team.id}/settings/team`);
    await expect(page.getByLabel("Name", { exact: true })).toBeVisible();
    await checkPage(page, "Team settings", settingsControls(page));
  });

  test("fits platform teams to phones, enlarged text and right-to-left layout", async ({
    page,
  }) => {
    test.slow();
    const team = await createTeam();
    await signInResearcher(page, platformAdministrator);

    await page.goto("/platform/teams");
    const link = page.getByRole("link", { name: team.name });
    await expect(link).toBeVisible();
    await checkPage(page, "Platform teams", [
      link,
      button(page, "Create team"),
    ]);
    await button(page, "Create team").click();
    await checkDialog(page, "Create team", (dialog) => [
      dialog.getByLabel("Name", { exact: true }),
      button(dialog, "Cancel"),
      button(dialog, "Create team"),
    ]);

    await page.goto(`/platform/teams/${team.id}`);
    await expect(page.getByLabel(`Role of ${member}`)).toBeVisible();
    await expect(
      page.getByRole("listitem").filter({ hasText: team.invitee }),
    ).toBeVisible();
    await checkPage(page, team.name, [
      ...settingsControls(page),
      ...memberControls(page, team.invitee),
    ]);
  });
});
