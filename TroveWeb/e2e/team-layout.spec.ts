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
  { width: 1280, height: 720, textScale: 2 },
].flatMap((layout) =>
  (["ltr", "rtl"] as const).map((direction) => ({ ...layout, direction })),
);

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

/** What does not fit the width of the viewport, is cut off, or covers another control. */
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
      if (
        getComputedStyle(element).textOverflow === "ellipsis" &&
        element.scrollWidth > element.clientWidth + 1
      )
        problems.push(`${describe(element)} is cut off.`);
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

/** Checks an open team page in every layout, and restores the layout of the browser project. */
const checkPage = async (page: Page, title: string) => {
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

/** Checks the open dialog in every layout, and that each of its controls can be scrolled into view. */
const checkDialog = async (page: Page, name: string) => {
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
      const controls = dialog
        .getByRole("heading")
        .or(dialog.getByRole("button"))
        .or(dialog.getByRole("combobox"))
        .or(dialog.getByRole("radio"));
      for (const control of await controls.all()) {
        await control.scrollIntoViewIfNeeded();
        await expect(control).toBeInViewport({ ratio: 0.99 });
      }
    });
  if (initialSize)
    await applyLayout(page, {
      ...initialSize,
      textScale: 1,
      direction: "ltr",
    });
};

test.describe("team page layout", () => {
  const teams: string[] = [];
  const createTeam = async () => {
    const team = await createTeamWithMembers("Layout Lab");
    teams.push(team.id);
    // An identity nobody signs in with, so no other test accepts the invitation.
    const invitee = `${uniqueName("invitee").replace(" ", "-")}@example.com`;
    await invite(teamAdministrator, team.id, invitee, "researcher");
    return { ...team, invitee };
  };
  test.afterEach(async () => {
    for (const groupId of teams.splice(0))
      await removeMembership(groupId, member);
  });

  test("fits phones, enlarged text and right-to-left layout for team administrators", async ({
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

    await page.goto(`/${team.id}/settings/members`);
    await expect(page.getByLabel(`Role of ${member}`)).toBeVisible();
    const invitation = page
      .getByRole("listitem")
      .filter({ hasText: team.invitee });
    // The expiry is written in the digits of the locale.
    await expect(invitation.locator("time")).toHaveText(/[٠-٩]/);
    await checkPage(page, "Team members");

    await page.getByRole("button", { name: `Remove ${member}` }).click();
    await checkDialog(page, "Remove member");
    await page.keyboard.press("Escape");
    await page.getByRole("button", { name: "Invite", exact: true }).click();
    await checkDialog(page, `Invite to ${team.name}`);
    const dialog = page.getByRole("dialog");
    await dialog
      .getByLabel("Email address")
      .fill(`${uniqueName("invitee").replace(" ", "-")}@example.com`);
    await dialog.getByRole("button", { name: "Invite", exact: true }).click();
    await checkDialog(page, "Invitation created");

    await page.goto(`/${team.id}/settings/access`);
    await expect(page.getByRole("group", { name: member })).toBeVisible();
    await checkPage(page, "Study access");

    await page.goto(`/${team.id}/settings/team`);
    await expect(page.getByLabel("Name", { exact: true })).toBeVisible();
    await checkPage(page, "Team settings");
  });

  test("fits phones, enlarged text and right-to-left layout for platform administrators", async ({
    page,
  }) => {
    test.slow();
    const team = await createTeam();
    await signInResearcher(page, platformAdministrator);

    await page.goto("/platform/teams");
    await expect(page.getByRole("link", { name: team.name })).toBeVisible();
    await checkPage(page, "Platform teams");
    await page.getByRole("button", { name: "Create team" }).click();
    await checkDialog(page, "Create team");

    await page.goto(`/platform/teams/${team.id}`);
    await expect(page.getByLabel(`Role of ${member}`)).toBeVisible();
    await expect(
      page.getByRole("listitem").filter({ hasText: team.invitee }),
    ).toBeVisible();
    await checkPage(page, team.name);
  });
});
