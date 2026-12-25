//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { readFileSync } from "node:fs";
import { mkdir, writeFile } from "node:fs/promises";
import { join, resolve } from "node:path";
import type { Page, Response } from "@playwright/test";
import {
  zPublishedStudyResponse,
  zQuestionnaireComponentResponse,
  zStudyDraftValidation,
  zStudyResponse,
  zStudyPatchInput,
} from "../src/lib/api/generated/zod.gen";
import { expect, openNewStudyDialog, test } from "./fixtures";

const questionnaire = JSON.stringify({
  resourceType: "Questionnaire",
  id: "wellbeing-questionnaire",
  language: "en-US",
  meta: {
    profile: [
      "https://grovealliance.org/fhir/questionnaire/StructureDefinition/grove-questionnaire",
    ],
  },
  extension: [
    {
      url: "http://hl7.org/fhir/StructureDefinition/artifact-versionAlgorithm",
      valueCoding: {
        system: "http://hl7.org/fhir/version-algorithm",
        code: "semver",
      },
    },
  ],
  url: "https://example.org/fhir/Questionnaire/wellbeing",
  version: "1.0.0",
  title: "Daily wellbeing",
  status: "active",
  subjectType: ["Patient"],
  item: [
    {
      linkId: "wellbeing",
      text: "How are you feeling today?",
      type: "string",
    },
  ],
});

const openNewComponentDialog = async (page: Page) => {
  const firstComponentButton = page.getByRole("button", {
    name: "Create component",
  });
  const listedComponent = page.getByRole("table").getByRole("link");
  // The configuration overview has its own empty-state button, so first wait for the
  // components route, then until its list has loaded into the empty state or a list.
  await expect(page).toHaveURL(/\/configuration\/components\/?$/);
  await expect(firstComponentButton.or(listedComponent).first()).toBeVisible();
  if (await firstComponentButton.isVisible()) {
    await firstComponentButton.click();
  } else {
    await page.getByRole("button", { name: "Add component" }).click();
  }
  await expect(
    page.getByRole("dialog", { name: "Choose a component type" }),
  ).toBeVisible();
};

const chooseComponentType = async (page: Page, name: string) => {
  await openNewComponentDialog(page);
  await page.getByRole("radio", { name }).check();
  await page.getByRole("link", { name: "Create component" }).click();
};

const completeReadiness = async (page: Page) => {
  for (const [name, value] of Object.entries({
    Aims: "Measure daily activity",
    Population: "Adults",
    "Procedures and collected data": "Answer a daily survey",
    "Participant burden": "Five minutes a day",
    "Data retention": "One year",
    Withdrawal: "Contact the coordinator",
    "Concern and incidental-finding route": "Contact the coordinator",
    "Responsible coverage": "The coordinator, on working days",
    "Co-enrollment policy": "Other studies are allowed",
  }))
    await page.getByRole("textbox", { name, exact: true }).fill(value);
  await page.getByRole("button", { name: "Add contact" }).press("Enter");
  const contact = page.getByRole("group", { name: "Contact 1", exact: true });
  await expect(contact.getByLabel("Name", { exact: true })).toBeFocused();
  await contact.getByLabel("Name", { exact: true }).fill("Study coordinator");
  await contact.getByLabel("Role", { exact: true }).fill("Coordinator");
  await contact
    .getByLabel("Email", { exact: true })
    .fill("coordinator@example.org");
  const saved = page.waitForResponse(
    (response) =>
      response.request().method() === "PATCH" &&
      /\/studies\/[^/]+$/.test(response.url()),
  );
  await page.getByRole("button", { name: "Save", exact: true }).click();
  expect((await saved).status()).toBe(200);
};

const consent =
  '<toggle id="agree" expected-value="true">I agree to take part.</toggle>';

const writeConsent = async (page: Page) => {
  await page.getByRole("link", { name: "Consent", exact: true }).click();
  await page
    .getByRole("textbox", { name: /^Consent title/ })
    .fill("Synthetic consent");
  await page.getByRole("button", { name: "Markdown", exact: true }).click();
  await page
    .getByRole("textbox", { name: "Consent Markdown", exact: true })
    .fill(consent);
  const saved = page.waitForResponse(
    (response) =>
      response.request().method() === "PATCH" &&
      /\/studies\/[^/]+$/.test(response.url()),
  );
  await page.getByRole("button", { name: "Save", exact: true }).click();
  expect((await saved).status()).toBe(200);
};

const reviewPublicationCandidate = async (page: Page) => {
  await page.getByRole("button", { name: "Publish", exact: true }).click();
  await expect(page.getByRole("button", { name: "Publish v1" })).toHaveCount(0);
  const validationResponse = page.waitForResponse(
    (response) =>
      response.request().method() === "POST" &&
      /\/api\/v0\/studies\/[^/]+\/draft\/validations$/.test(response.url()),
  );
  await page
    .getByRole("button", { name: "Validate draft", exact: true })
    .click();
  const validated = await validationResponse;
  expect(validated.status()).toBe(201);
  const report = zStudyDraftValidation.parse(await validated.json());
  expect(report.status).toBe("valid");
  const candidate = report.candidate;
  if (!candidate) throw new Error("A valid draft must return a candidate");
  await expect(
    page.getByRole("heading", { name: "Review publication candidate" }),
  ).toBeVisible();
  await expect(page.getByText(candidate.id, { exact: true })).toBeVisible();
  await expect(
    page.getByText(candidate.bundleSha256, { exact: true }),
  ).toBeVisible();
  expect((await validated.request().allHeaders())["if-match"]).toBe(
    `"${report.draftRevision}"`,
  );
  return { ...candidate, draftRevision: report.draftRevision };
};

test.describe("study authoring", () => {
  test("persists enrollment settings together with participation criteria", async ({
    researcherPage: page,
  }) => {
    const title = `Enrollment E2E ${Date.now()}`;
    await openNewStudyDialog(page);
    await page.getByLabel("Study title").fill(title);
    await page.getByRole("button", { name: "Create study" }).click();
    await expect(page).toHaveURL(/\/configuration$/);
    await page.getByTestId("edit-enrollment").click();
    const addCriterion = page.getByRole("button", {
      name: "Add participation criterion",
    });
    if (await addCriterion.isVisible()) await addCriterion.click();
    await page.getByRole("button", { name: "Add rule", exact: true }).click();
    await page.getByRole("spinbutton", { name: "Minimum age" }).fill("21");
    await page
      .getByRole("radio", { name: /^Requires invitation code/ })
      .check();
    await page.getByRole("radio", { name: /^Unlisted/ }).check();
    const saved = page.waitForResponse(
      (response) =>
        response.request().method() === "PATCH" &&
        /\/studies\/[^/]+$/.test(response.url()),
    );
    await page.getByRole("button", { name: "Save", exact: true }).click();
    expect((await saved).status()).toBe(200);
    await page.reload({ waitUntil: "commit" });
    await expect(
      page.getByRole("spinbutton", { name: "Minimum age" }),
    ).toHaveValue("21");
    await expect(
      page.getByRole("radio", { name: /^Requires invitation code/ }),
    ).toBeChecked();
    await expect(page.getByRole("radio", { name: /^Unlisted/ })).toBeChecked();
  });

  test("keeps translated facts separate and contacts shared", async ({
    researcherPage: page,
  }) => {
    await openNewStudyDialog(page);
    await page.getByLabel("Study title").fill(`Readiness E2E ${Date.now()}`);
    await page.getByRole("button", { name: "Create study" }).click();
    await page.getByTestId("edit-general").click();
    await completeReadiness(page);
    await page.getByLabel("Add a language").fill("de");
    await page.getByRole("button", { name: "Add", exact: true }).click();
    const aims = page.getByRole("textbox", { name: "Aims", exact: true });
    await expect(aims).toHaveValue("");
    await expect(page.getByLabel("Email", { exact: true })).toHaveValue(
      "coordinator@example.org",
    );
    await page
      .getByRole("textbox", { name: /^Title\b/ })
      .fill("Aktivitätsstudie");
    await aims.fill("Aktivität beschreiben");
    const saved = page.waitForResponse(
      (response) =>
        response.request().method() === "PATCH" &&
        /\/studies\/[^/]+$/.test(response.url()),
    );
    const studyPatch = "**/studies/*";
    let release!: () => void;
    const hold = new Promise<void>((resolve) => {
      release = resolve;
    });
    await page.route(studyPatch, async (route) => {
      if (route.request().method() === "PATCH") await hold;
      await route.continue();
    });
    try {
      await aims.press("Control+Enter");
      await expect(aims).toBeDisabled();
      await expect(page.getByLabel("Email", { exact: true })).toBeDisabled();
      await expect(
        page.getByRole("button", { name: "Add contact" }),
      ).toBeDisabled();
      await expect(
        page.getByRole("button", { name: "Remove contact 1" }),
      ).toBeDisabled();
    } finally {
      release();
    }
    const response = await saved;
    expect(response.status()).toBe(200);
    await page.unroute(studyPatch);
    const translated = zStudyResponse.parse(await response.json());
    expect(translated.readinessFacts).toMatchObject({
      content: {
        en: { aims: "Measure daily activity" },
        de: { aims: "Aktivität beschreiben" },
      },
      contacts: [{ email: "coordinator@example.org" }],
    });
    await expect(aims).toBeEnabled();
    await page.getByRole("button", { name: "Remove language" }).click();
    const removal = page.waitForResponse(
      (result) =>
        result.url() === response.url() &&
        result.request().method() === "PATCH",
    );
    await page
      .getByRole("dialog")
      .getByRole("button", { name: "Delete language" })
      .click();
    const removed = await removal;
    expect(removed.status()).toBe(200);
    expect(await removed.request().headerValue("if-match")).toBe(
      `"${translated.draftRevision}"`,
    );
    const expected = {
      details: {
        ...translated.details,
        content: { en: translated.details.content.en },
      },
      readinessFacts: {
        ...translated.readinessFacts,
        content: { en: translated.readinessFacts.content.en },
      },
    };
    expect(removed.request().postDataJSON()).toEqual(expected);
    const persisted = zStudyResponse.parse(await removed.json());
    expect(persisted.details).toEqual(expected.details);
    expect(persisted.readinessFacts).toEqual(expected.readinessFacts);
    await page.reload();
    await page.getByLabel("Add a language").fill("de");
    await page.getByRole("button", { name: "Add", exact: true }).click();
    await expect(aims).toHaveValue("");
    await expect(page.getByLabel("Email", { exact: true })).toHaveValue(
      "coordinator@example.org",
    );
  });

  test("keeps the implicit editing language and revision when the source changes", async ({
    researcherPage: page,
  }) => {
    test.slow();
    await openNewStudyDialog(page);
    await page.getByLabel("Study title").fill("Source language refetch");
    const created = page.waitForResponse(
      (response) =>
        response.request().method() === "POST" &&
        /\/groups\/[^/]+\/studies$/.test(response.url()),
    );
    await page.getByRole("button", { name: "Create study" }).click();
    const original = zStudyResponse.parse(await (await created).json());
    await page.getByTestId("edit-general").click();
    const aims = page.getByRole("textbox", { name: "Aims", exact: true });
    await aims.fill("Unsaved source wording");
    const other = await page.context().newPage();
    try {
      await other.goto(page.url());
      await other.getByLabel("Add a language").fill("de");
      await other.getByRole("button", { name: "Add", exact: true }).click();
      const title = other.getByRole("textbox", { name: /^Title\b/ });
      await expect(title).toHaveValue("");
      await title.fill("Deutscher Titel");
      const studyPath = "**/studies/" + original.id;
      const patch = (tab: Page) =>
        tab.waitForResponse(
          (response) =>
            response.url().endsWith("/studies/" + original.id) &&
            response.request().method() === "PATCH",
        );
      const saved = patch(other);
      await other.getByRole("button", { name: "Save", exact: true }).click();
      expect((await saved).status()).toBe(200);
      const switched = patch(other);
      await other.getByRole("button", { name: "Make source language" }).click();
      expect((await switched).status()).toBe(200);
      const refetched = page.waitForResponse(studyPath);
      await page.bringToFront();
      await page.evaluate(() =>
        window.dispatchEvent(new Event("visibilitychange")),
      );
      expect(
        zStudyResponse.parse(await (await refetched).json()).details
          .sourceLanguage,
      ).toBe("de");
      await expect(aims).toHaveAttribute(
        "lang",
        original.details.sourceLanguage,
      );
      await expect(aims).toHaveValue("Unsaved source wording");
      const stale = patch(page);
      await page.getByRole("button", { name: "Save", exact: true }).click();
      const rejected = await stale;
      expect(rejected.status()).toBe(412);
      expect(await rejected.request().headerValue("if-match")).toBe(
        `"${original.draftRevision}"`,
      );
      const body = zStudyPatchInput.parse(rejected.request().postDataJSON());
      expect(Object.keys(body.readinessFacts?.content ?? {})).toEqual([
        original.details.sourceLanguage,
      ]);
      expect(
        body.readinessFacts?.content[original.details.sourceLanguage]?.aims,
      ).toBe("Unsaved source wording");
    } finally {
      await other.close();
    }
  });

  test("preserves unsaved work and rejects a stale draft from another tab", async ({
    researcherPage: page,
  }, testInfo) => {
    // This covers two-tab editing, explicit reload, validation and stale publication.
    test.slow();
    const original = `Revision E2E ${Date.now()}-${testInfo.project.name}`;
    await openNewStudyDialog(page);
    await page.getByLabel("Study title").fill(original);
    await page.getByRole("button", { name: "Create study" }).click();
    await expect(page).toHaveURL(/\/configuration$/);
    await expect(
      page.getByRole("button", { name: original, exact: true }),
    ).toBeVisible();
    await writeConsent(page);
    await page
      .getByRole("link", { name: "Configuration", exact: true })
      .click();
    await page.getByTestId("edit-general").click();
    const title = page.getByRole("textbox", { name: /^Title\b/ });
    await expect(title).toHaveValue(original);
    await completeReadiness(page);
    const other = await page.context().newPage();
    try {
      await other.goto(page.url());
      const otherTitle = other.getByRole("textbox", { name: /^Title\b/ });
      await expect(otherTitle).toHaveValue(original);
      await title.fill(`${original} unsaved`);
      await otherTitle.fill(`${original} newer`);
      const saved = other.waitForResponse(
        (response) =>
          response.request().method() === "PATCH" &&
          /\/studies\/[^/]+$/.test(response.url()),
      );
      await other.getByRole("button", { name: "Save", exact: true }).click();
      expect((await saved).status()).toBe(200);
      await page.bringToFront();
      await expect(title).toHaveValue(`${original} unsaved`);
      const rejected = page.waitForResponse(
        (response) =>
          response.request().method() === "PATCH" &&
          /\/studies\/[^/]+$/.test(response.url()),
      );
      await page.getByRole("button", { name: "Save", exact: true }).click();
      expect((await rejected).status()).toBe(412);
      await expect(
        page.getByText("The study draft has changed", { exact: true }),
      ).toBeVisible();
      await expect(title).toHaveValue(`${original} unsaved`);
      page.once("dialog", (dialog) => {
        void dialog.accept();
      });
      await Promise.all([
        page.waitForEvent("domcontentloaded"),
        page.getByRole("button", { name: "Reload draft", exact: true }).click(),
      ]);
      await expect(title).toHaveValue(`${original} newer`);

      const candidate = await reviewPublicationCandidate(page);
      await otherTitle.fill(`${original} changed after validation`);
      const changed = other.waitForResponse(
        (response) =>
          response.request().method() === "PATCH" &&
          /\/studies\/[^/]+$/.test(response.url()),
      );
      await other.getByRole("button", { name: "Save", exact: true }).click();
      expect((await changed).status()).toBe(200);
      await page.bringToFront();
      await expect(page.getByText(candidate.id, { exact: true })).toBeVisible();
      const refused = page.waitForResponse(
        (response) =>
          response.request().method() === "POST" &&
          /\/studies\/[^/]+\/publish$/.test(response.url()),
      );
      await page
        .getByRole("button", { name: "Publish v1", exact: true })
        .click();
      const stalePublication = await refused;
      expect(stalePublication.status()).toBe(412);
      expect(stalePublication.request().postDataJSON()).toEqual({
        validationId: candidate.id,
      });
      expect((await stalePublication.request().allHeaders())["if-match"]).toBe(
        `"${candidate.draftRevision}"`,
      );
      await expect(
        page.getByRole("button", { name: "Reload and review", exact: true }),
      ).toBeVisible();
      await expect(
        page.getByRole("button", { name: "Publish v1", exact: true }),
      ).toHaveCount(0);
    } finally {
      await other.close();
    }
  });

  test("keeps questionnaire saves, uploads and conflicts bound to the editing snapshot", async ({
    researcherPage: page,
  }, testInfo) => {
    test.slow();
    const name = `Questionnaire revisions ${Date.now()}-${testInfo.project.name}`;
    await openNewStudyDialog(page);
    await page.getByLabel("Study title").fill(name);
    await page.getByRole("button", { name: "Create study" }).click();
    await expect(page).toHaveURL(/\/configuration$/);
    await page.getByRole("link", { name: "Components", exact: true }).click();
    await chooseComponentType(page, "Questionnaire");

    const componentName = (tab: Page) =>
      tab.getByRole("textbox", { name: /^Name An internal identifier\b/ });
    const raw = page.getByRole("textbox", {
      name: /^FHIR questionnaire JSON\b/,
    });
    const english = page.getByRole("checkbox", { name: "en-US", exact: true });
    const save = (tab: Page) =>
      tab.getByRole("button", { name: "Save", exact: true });
    const componentEndpoint = "**/components/questionnaire/*";
    const questionnaireResponse = (method: string) => (response: Response) =>
      response.request().method() === method &&
      /\/components\/questionnaire\/[^/]+$/.test(response.url());
    const questionnairePut = questionnaireResponse("PUT");
    const questionnaireGet = questionnaireResponse("GET");

    await componentName(page).fill(name);
    await page.getByRole("tab", { name: "JSON", exact: true }).click();
    await raw.fill(questionnaire);
    await save(page).click();
    const componentLink = page.getByRole("link", { name, exact: true });
    await expect(componentLink).toBeVisible();
    const loaded = page.waitForResponse(questionnaireGet);
    await componentLink.click();
    const original = zQuestionnaireComponentResponse.parse(
      await (await loaded).json(),
    );
    expect(original.draftRevision).toBeDefined();
    await page.getByRole("tab", { name: "JSON", exact: true }).click();
    await expect(english).toBeChecked();

    // A held File.text() can complete after raw edits, another upload or a page restore.
    await page.evaluate(() => {
      // eslint-disable-next-line @typescript-eslint/unbound-method -- the wrapper calls it with the original file
      const read = File.prototype.text;
      File.prototype.text = function () {
        if (!this.name.startsWith("held-")) return read.call(this);
        return new Promise<string>((resolve) => {
          window.addEventListener(
            this.name,
            (event) => resolve((event as CustomEvent<string>).detail),
            { once: true },
          );
        });
      };
    });
    const upload = (name: string, text: string) =>
      page
        .locator('input[type="file"][accept*="application/fhir+json"]')
        .setInputFiles({
          name,
          mimeType: "application/json",
          buffer: Buffer.from(text),
        });
    const finishUpload = (name: string, text: string) =>
      page.evaluate(
        async ({ name, text }) => {
          window.dispatchEvent(new CustomEvent(name, { detail: text }));
          // Allow the file handler and its React update to finish.
          await new Promise(requestAnimationFrame);
        },
        { name, text },
      );
    const restorePage = () =>
      page.evaluate(() => {
        window.dispatchEvent(
          new PageTransitionEvent("pagehide", { persisted: true }),
        );
        window.dispatchEvent(
          new PageTransitionEvent("pageshow", { persisted: true }),
        );
      });
    const uploaded = questionnaire + "\n\n";
    await upload("held-edit.json", uploaded);
    await raw.fill(questionnaire + " ");
    await finishUpload("held-edit.json", uploaded);
    await expect(raw).toHaveValue(questionnaire + " ");

    await upload("held-older.json", "{");
    await upload("newer.json", uploaded);
    await expect(raw).toHaveValue(uploaded);
    await finishUpload("held-older.json", "{");
    await expect(
      page.getByText("Invalid JSON file.", { exact: false }),
    ).toHaveCount(0);

    await upload("held-restored.json", questionnaire);
    await restorePage();
    await finishUpload("held-restored.json", questionnaire);
    await expect(raw).toHaveValue(uploaded);
    await raw.fill(questionnaire);

    // PUT and the first post-commit GET can describe different approval states
    // even with the same revision and exact resource bytes.
    let approvedWrite:
      ReturnType<typeof zQuestionnaireComponentResponse.parse> | undefined;
    let releaseApprovalRead!: () => void;
    const holdApprovalRead = new Promise<void>((resolve) => {
      releaseApprovalRead = resolve;
    });
    let approvalReadStarted!: () => void;
    const approvalRead = new Promise<void>((resolve) => {
      approvalReadStarted = resolve;
    });
    let approvalReads = 0;
    await page.route(componentEndpoint, async (route) => {
      const response = await route.fetch();
      if (route.request().method() === "PUT" && response.ok()) {
        const data = zQuestionnaireComponentResponse.parse(
          await response.json(),
        );
        approvedWrite = {
          ...data,
          languageApprovals: [
            {
              id: "41fb8aea-302b-4657-9cb2-100000000001",
              componentId: data.id,
              sha256: data.sha256,
              language: "en-US",
              approvedAt: "2026-10-01T00:00:00Z",
            },
          ],
        };
        return route.fulfill({ response, json: approvedWrite });
      }
      if (
        route.request().method() === "GET" &&
        approvedWrite &&
        response.ok()
      ) {
        if (++approvalReads === 1) {
          approvalReadStarted();
          await holdApprovalRead;
        }
        await route
          .fulfill({
            response,
            json: {
              ...approvedWrite,
              languageApprovals: approvedWrite.languageApprovals.map(
                (approval) => ({
                  ...approval,
                  revokedAt: "2026-10-02T00:00:00Z",
                }),
              ),
            },
          })
          .catch(() => undefined); // The first request can be canceled on pagehide.
        return;
      }
      return route.fulfill({ response });
    });
    await componentName(page).fill("Clean acknowledgement");
    const cleanPut = page.waitForResponse(questionnairePut);
    await save(page).click();
    const cleanResponse = await cleanPut;
    expect(cleanResponse.status()).toBe(200);
    expect((await cleanResponse.request().allHeaders())["if-match"]).toBe(
      `"${original.draftRevision}"`,
    );
    const cleanBaseline = zQuestionnaireComponentResponse.parse(
      await cleanResponse.json(),
    );
    const saved = page.getByRole("button", { name: "Saved", exact: true });
    try {
      await approvalRead;
      await expect(saved).toBeDisabled();
      await componentName(page).fill("Edited during refresh");
      await expect(save(page)).toBeEnabled();
      const resumedRead = page.waitForResponse(questionnaireGet);
      await restorePage();
      expect((await resumedRead).status()).toBe(200);
      expect(approvalReads).toBeGreaterThanOrEqual(2);
    } finally {
      releaseApprovalRead();
    }
    await expect(save(page)).toBeEnabled();
    await expect(componentName(page)).toHaveValue("Edited during refresh");
    await expect(
      page.getByText("American English (en-US): Approved", { exact: true }),
    ).toBeVisible();
    await componentName(page).fill("Clean acknowledgement");
    await expect(saved).toBeDisabled();
    await expect(
      page.getByRole("button", { name: "Saved", exact: true }),
    ).toBeVisible();
    await expect(
      page.getByText("American English (en-US): Awaiting approval", {
        exact: true,
      }),
    ).toBeVisible();
    await expect(
      page.getByText("American English (en-US): Approved", { exact: true }),
    ).toHaveCount(0);
    await page.unroute(componentEndpoint);

    for (const [edit, revert] of [
      [
        () => componentName(page).fill("Dirty name"),
        () => componentName(page).fill("Clean acknowledgement"),
      ],
      [() => raw.fill(questionnaire + " "), () => raw.fill(questionnaire)],
      [() => english.uncheck(), () => english.check()],
    ]) {
      await edit();
      await expect(save(page)).toBeEnabled();
      await expect(
        page.getByRole("button", { name: "Saved", exact: true }),
      ).toHaveCount(0);
      await revert();
      await expect(saved).toBeDisabled();
    }

    const submitted = questionnaire.replace(
      "Daily wellbeing",
      "Submitted wording",
    );
    const unsaved =
      questionnaire.replace("Daily wellbeing", "Later wording") + "\n ";
    await componentName(page).fill("Submitted name");
    await raw.fill(submitted);
    let release!: () => void;
    const hold = new Promise<void>((resolve) => {
      release = resolve;
    });
    let started!: () => void;
    const putStarted = new Promise<void>((resolve) => {
      started = resolve;
    });
    let releaseRefresh!: () => void;
    const holdRefresh = new Promise<void>((resolve) => {
      releaseRefresh = resolve;
    });
    let refreshStarted!: () => void;
    const refreshing = new Promise<void>((resolve) => {
      refreshStarted = resolve;
    });
    let writeCommitted = false;
    const holdAfterPut: Parameters<Page["route"]>[1] = async (route) => {
      if (route.request().method() === "PUT") {
        started();
        await hold;
        const response = await route.fetch();
        writeCommitted = response.ok();
        return route.fulfill({ response });
      }
      if (route.request().method() === "GET" && writeCommitted) {
        refreshStarted();
        await holdRefresh;
        // The page transition may have canceled this request.
        await route.continue().catch(() => undefined);
        return;
      }
      await route.continue();
    };
    await page.route(componentEndpoint, holdAfterPut);
    const firstSave = page.waitForResponse(questionnairePut);
    try {
      await save(page).click();
      await putStarted;
      await componentName(page).fill("Later name");
      await raw.fill(unsaved);
      await english.uncheck();
    } finally {
      release();
    }
    const committedResponse = await firstSave;
    expect(committedResponse.status()).toBe(200);
    try {
      await refreshing;
      await expect(save(page)).toBeEnabled();
      await restorePage();
    } finally {
      releaseRefresh();
      await page.unroute(componentEndpoint, holdAfterPut);
    }
    expect((await committedResponse.request().allHeaders())["if-match"]).toBe(
      `"${cleanBaseline.draftRevision}"`,
    );
    expect(committedResponse.request().postDataJSON()).toEqual({
      name: "Submitted name",
      data: { questionnaire: submitted },
      administrationLanguages: ["en-US"],
    });
    const committed = zQuestionnaireComponentResponse.parse(
      await committedResponse.json(),
    );
    expect(committed.draftRevision).toBeDefined();
    expect(committed.draftRevision).not.toBe(cleanBaseline.draftRevision);
    await expect(save(page)).toBeEnabled();
    await expect(
      page.getByRole("button", { name: "Saved", exact: true }),
    ).toHaveCount(0);
    await expect(componentName(page)).toHaveValue("Later name");
    await expect(raw).toHaveValue(unsaved);
    await expect(english).not.toBeChecked();
    await expect(
      page.getByText("Save your edits before changing approvals."),
    ).toBeVisible();

    await page.route(componentEndpoint, async (route) => {
      if (route.request().method() === "PUT") {
        return route.fulfill({ status: 500, json: { title: "Save failed" } });
      }
      await route.continue();
    });
    const failedRetry = page.waitForResponse(questionnairePut);
    await save(page).click();
    const failed = await failedRetry;
    expect(failed.status()).toBe(500);
    expect((await failed.request().allHeaders())["if-match"]).toBe(
      `"${committed.draftRevision}"`,
    );
    const error = page.getByRole("button", { name: "Error", exact: true });
    await expect(error).toBeEnabled();
    await expect(saved).toHaveCount(0);
    await expect(componentName(page)).toHaveValue("Later name");
    await expect(raw).toHaveValue(unsaved);
    await page.unroute(componentEndpoint);

    const other = await page.context().newPage();
    try {
      await other.goto(page.url());
      await expect(componentName(other)).toHaveValue("Submitted name");
      await componentName(other).fill("Competing name");
      const competing = other.waitForResponse(questionnairePut);
      await save(other).click();
      const competingResponse = await competing;
      expect(competingResponse.status()).toBe(200);
      const competingDraft = zQuestionnaireComponentResponse.parse(
        await competingResponse.json(),
      );
      await page.bringToFront();
      await page.evaluate(() => {
        // eslint-disable-next-line @typescript-eslint/unbound-method -- the wrapper calls it with the original response
        const read = Response.prototype.text;
        Response.prototype.text = function () {
          if (
            this.status !== 412 ||
            !this.url.includes("/components/questionnaire/")
          )
            return read.call(this);
          document.body.dataset.questionnaireConflictBody = "suspended";
          return new Promise<string>((_resolve, reject) => {
            window.addEventListener(
              "pagehide",
              () => reject(new DOMException("Body canceled", "AbortError")),
              { once: true },
            );
          });
        };
      });
      const rejected = page.waitForResponse(questionnairePut);
      await page.getByRole("button", { name: /^(Error|Save)$/ }).click();
      const stale = await rejected;
      expect(stale.status()).toBe(412);
      expect((await stale.request().allHeaders())["if-match"]).toBe(
        `"${committed.draftRevision}"`,
      );
      expect(stale.request().postDataJSON()).toEqual({
        name: "Later name",
        data: { questionnaire: unsaved },
        administrationLanguages: [],
      });
      await expect(page.locator("body")).toHaveAttribute(
        "data-questionnaire-conflict-body",
        "suspended",
      );
      await restorePage();
      await expect(
        page.getByText("The study draft has changed", { exact: true }),
      ).toBeVisible();
      await expect(componentName(page)).toHaveValue("Later name");
      await expect(raw).toHaveValue(unsaved);
      await expect(english).not.toBeChecked();
      await expect(
        page.getByRole("button", { name: "Validate saved questionnaire" }),
      ).toBeDisabled();

      await expect(
        page.getByRole("button", { name: /^(Error|Save)$/ }),
      ).toBeDisabled();
      // Returning the visible fields to their baseline must not let a
      // background read replace the conflicted snapshot.
      const competingRead = page.waitForResponse(questionnaireGet);
      await componentName(page).fill("Submitted name");
      await raw.fill(submitted);
      await english.check();
      await page.evaluate(() =>
        window.dispatchEvent(new Event("visibilitychange")),
      );
      expect((await competingRead).status()).toBe(200);
      await expect(componentName(page)).toHaveValue("Submitted name");
      await expect(
        page.getByRole("button", { name: /^(Error|Save)$/ }),
      ).toBeDisabled();

      await page.reload();
      await expect(componentName(page)).toHaveValue("Competing name");
      await expect(save(page)).toBeDisabled();
      await componentName(page).fill("Reviewed after reload");
      const afterReload = page.waitForResponse(questionnairePut);
      await save(page).click();
      const accepted = await afterReload;
      expect(accepted.status()).toBe(200);
      expect((await accepted.request().allHeaders())["if-match"]).toBe(
        `"${competingDraft.draftRevision}"`,
      );
      await expect(saved).toBeDisabled();
    } finally {
      await other.close();
    }
  });

  test("creates, schedules, and publishes a complete study", async ({
    researcherPage: page,
  }, testInfo) => {
    // This journey includes login, three component forms, scheduling and publication.
    // Allow the full workflow its own budget without relaxing individual assertions.
    test.slow();

    const suffix = `${Date.now()}-${testInfo.project.name}`;
    const studyTitle = `Authoring E2E ${suffix}`;
    const informationName = `Welcome ${suffix}`;
    const questionnaireName = `Wellbeing ${suffix}`;
    const healthDataName = `Vitals ${suffix}`;

    await expect(
      page.getByText("Schmiedmayer Lab", { exact: true }),
    ).toBeVisible();

    await openNewStudyDialog(page);
    await page.getByLabel("Study title").fill(studyTitle);
    await page.getByRole("button", { name: "Create study" }).click();
    await expect(
      page.getByRole("button", { name: studyTitle, exact: true }),
    ).toBeVisible();

    await page.getByTestId("edit-general").click();
    await completeReadiness(page);
    await writeConsent(page);
    await page.getByRole("link", { name: "Components", exact: true }).click();

    await chooseComponentType(page, "Information");
    await page.getByRole("textbox", { name: /^Name\b/ }).fill(informationName);
    await page.getByLabel(/Title/).fill("Welcome to the study");
    await page.getByLabel(/Lede/).fill("What to expect");
    await page
      .locator(".ProseMirror")
      .fill("Read this before getting started.");
    await page.getByRole("button", { name: "Save" }).click();
    await expect(
      page.getByRole("link", { name: informationName, exact: true }),
    ).toBeVisible();

    await page
      .getByRole("link", { name: informationName, exact: true })
      .click();

    // The form is disabled during a save, so no text can look saved without being sent.
    const lede = page.getByLabel(/Lede/);
    const content = page.locator(".ProseMirror");
    let releaseSave!: () => void;
    const saveHold = new Promise<void>((resolve) => {
      releaseSave = resolve;
    });
    const component = "**/components/informational/*";
    await page.route(component, async (route) => {
      if (route.request().method() === "PUT") await saveHold;
      await route.continue();
    });
    const saveStarted = page.waitForRequest(
      (request) => request.method() === "PUT",
    );
    const componentSaved = page.waitForResponse(
      (response) => response.request().method() === "PUT",
    );
    await lede.fill("What happens next");
    await lede.press("Meta+Enter");
    await saveStarted;
    await expect(lede).toBeDisabled();
    await expect(content).toHaveAttribute("contenteditable", "false");
    releaseSave();
    expect((await componentSaved).status()).toBe(200);
    await expect(lede).toBeEnabled();
    await expect(lede).toBeFocused();
    await expect(content).toHaveAttribute("contenteditable", "true");
    await expect(lede).toHaveValue("What happens next");
    await page.unroute(component);
    await page.getByRole("button", { name: "Add schedule" }).click();
    const scheduleDialog = page.getByRole("dialog", { name: "Schedule" });
    const addSchedule = scheduleDialog.getByRole("button", {
      name: "Add schedule",
    });
    // Clearing one segment of a native time field leaves an incomplete time;
    // typing the segment again restores it.
    const status = (text: string) =>
      scheduleDialog.getByRole("status").filter({ hasText: text });
    const statusRegions = scheduleDialog.getByRole("status");
    const scheduleTime = scheduleDialog.getByLabel("Schedule time");
    await scheduleTime.fill("07:45");
    // The status regions exist before any message, so screen readers announce it.
    await expect(statusRegions).toHaveText([""]);
    await scheduleTime.blur();
    await scheduleTime.focus();
    await scheduleTime.press("Backspace");
    await expect(scheduleTime).toHaveValue("");
    await expect(scheduleTime).toHaveAttribute("aria-invalid", "true");
    await expect(scheduleTime).toHaveAccessibleDescription(
      "Enter a complete schedule time.",
    );
    await expect(status("Enter a complete schedule time.")).toBeVisible();
    await expect(addSchedule).toBeDisabled();
    await scheduleTime.pressSequentially("06");
    await expect(scheduleTime).toHaveValue("06:45");
    await expect(scheduleTime).toHaveAttribute("aria-invalid", "false");
    await expect(scheduleTime).toHaveAccessibleDescription("");
    await expect(statusRegions).toHaveText([""]);
    await expect(addSchedule).toBeEnabled();
    await scheduleDialog.getByLabel("Enable notifications").check();
    await expect(statusRegions).toHaveText(["", ""]);
    await scheduleDialog.getByLabel("Remind at a set time").check();
    const reminderTime = scheduleDialog.getByLabel("Reminder time");
    await reminderTime.fill("09:15");
    await reminderTime.blur();
    await reminderTime.focus();
    await reminderTime.press("Backspace");
    await expect(reminderTime).toHaveValue("");
    await expect(reminderTime).toHaveAttribute("aria-invalid", "true");
    await expect(reminderTime).toHaveAccessibleDescription(
      "Enter a complete reminder time.",
    );
    await expect(status("Enter a complete reminder time.")).toBeVisible();
    await expect(addSchedule).toBeDisabled();
    await reminderTime.pressSequentially("08");
    await expect(reminderTime).toHaveValue("08:15");
    await expect(reminderTime).toHaveAttribute("aria-invalid", "false");
    await expect(reminderTime).toHaveAccessibleDescription("");
    await expect(statusRegions).toHaveText(["", ""]);
    await expect(addSchedule).toBeEnabled();
    const scheduleResponse = page.waitForResponse(
      (response) =>
        response.request().method() === "POST" &&
        /\/components\/[^/]+\/schedules$/.test(response.url()),
    );
    await addSchedule.click();
    const createdSchedule = await scheduleResponse;
    expect(createdSchedule.status()).toBe(201);
    expect(await createdSchedule.json()).toMatchObject({
      scheduleDefinition: { pattern: { time: { hour: 6, minute: 45 } } },
      notification: true,
      reminderTime: { hour: 8, minute: 15 },
    });
    await expect(
      page.getByText("Schedule created", { exact: true }),
    ).toBeVisible();
    await page.getByRole("link", { name: "Back" }).click();

    await chooseComponentType(page, "Questionnaire");
    await page
      .getByRole("textbox", { name: /^Name\b/ })
      .fill(questionnaireName);
    await page.getByRole("tab", { name: "JSON", exact: true }).click();
    const exactJson = page.getByRole("textbox", {
      name: /^FHIR questionnaire JSON\b/,
    });
    await exactJson.fill(questionnaire);
    await page.getByRole("tab", { name: "Items", exact: true }).click();
    const items = page.getByRole("tabpanel", { name: "Items", exact: true });
    await items
      .getByRole("treeitem", { name: /How are you feeling today/ })
      .click();
    await items
      .getByRole("textbox", { name: "Question", exact: true })
      .fill("How are you feeling this morning?");
    await page.getByRole("tab", { name: "JSON", exact: true }).click();
    const editedQuestionnaire = await exactJson.inputValue();
    expect(JSON.parse(editedQuestionnaire)).toEqual(
      JSON.parse(
        questionnaire.replace(
          "How are you feeling today?",
          "How are you feeling this morning?",
        ),
      ),
    );
    await page.getByRole("button", { name: "Save" }).click();
    await expect(
      page.getByRole("link", { name: questionnaireName, exact: true }),
    ).toBeVisible();

    await page
      .getByRole("link", { name: questionnaireName, exact: true })
      .click();
    await page
      .getByRole("button", {
        name: "Approve American English (en-US)",
        exact: true,
      })
      .press("Enter");
    const revoke = page.getByRole("button", {
      name: "Revoke approval for American English (en-US)",
    });
    await expect(revoke).toBeEnabled();
    await revoke.press("Enter");
    const approve = page.getByRole("button", {
      name: "Approve American English (en-US)",
      exact: true,
    });
    await expect(approve).toBeEnabled();
    await approve.press("Enter");
    await expect(revoke).toBeEnabled();
    await page.getByRole("link", { name: "Back", exact: true }).click();
    await chooseComponentType(page, "Health data");
    await page.getByRole("textbox", { name: /^Name\b/ }).fill(healthDataName);
    await page.getByRole("combobox").click();
    await page.getByRole("option", { name: "Heart Rate", exact: true }).click();
    await page.getByRole("button", { name: "Save" }).click();
    await expect(
      page.getByRole("link", { name: healthDataName, exact: true }),
    ).toBeVisible();

    const candidate = await reviewPublicationCandidate(page);

    const publishResponse = page.waitForResponse(
      (response) =>
        response.request().method() === "POST" &&
        /\/api\/v0\/studies\/[^/]+\/publish$/.test(response.url()),
    );
    await page.getByRole("button", { name: "Publish v1" }).click();
    const accepted = await publishResponse;
    expect(accepted.status()).toBe(201);
    expect(accepted.request().postDataJSON()).toEqual({
      validationId: candidate.id,
    });
    expect((await accepted.request().allHeaders())["if-match"]).toBe(
      `"${candidate.draftRevision}"`,
    );
    await expect(page.getByText("Study published (v1)")).toBeVisible();

    await page.getByRole("button", { name: "Publish", exact: true }).click();
    await expect(
      page.getByText(/Current published revision: v1/),
    ).toBeVisible();
    await expect(
      page.getByRole("button", { name: "Validate draft", exact: true }),
    ).toBeVisible();
    await expect(page.getByRole("button", { name: "Publish v2" })).toHaveCount(
      0,
    );
  });

  test("publishes a questionnaire edited in both languages", async ({
    researcherPage: page,
  }, testInfo) => {
    test.slow();
    const name = `Bilingual ${Date.now()}-${testInfo.project.name}`;
    const imported = readFileSync(
      resolve(
        import.meta.dirname,
        "../../TroveAPI/Tests/Fixtures/MultilingualQuestionnaires/bilingual-de.json",
      ),
      "utf8",
      // The FHIR Validator refuses a response that answers an example.org canonical.
    ).replace("https://example.org/", "https://questionnaires.trove.test/");
    const save = async (method: string) => {
      const response = page.waitForResponse(
        (candidate) =>
          candidate.request().method() === method &&
          candidate.url().includes("/api/v0/studies/"),
      );
      await page.getByRole("button", { name: "Save", exact: true }).click();
      expect((await response).ok()).toBe(true);
      return response;
    };

    await openNewStudyDialog(page);
    await page.getByLabel("Study title").fill(name);
    await page.getByRole("button", { name: "Create study" }).click();
    await page.getByTestId("edit-general").click();
    await completeReadiness(page);
    await writeConsent(page);

    await page.getByRole("link", { name: "Components", exact: true }).click();
    await chooseComponentType(page, "Questionnaire");
    await page.getByRole("textbox", { name: /^Name\b/ }).fill(name);
    await page.getByRole("tab", { name: "JSON", exact: true }).click();
    await page
      .locator('input[type="file"][accept*="application/fhir+json"]')
      .setInputFiles({
        name: "bilingual-de.json",
        mimeType: "application/json",
        buffer: Buffer.from(imported),
      });
    await page.getByRole("checkbox", { name: "de", exact: true }).check();
    await save("POST");
    await page.getByRole("link", { name, exact: true }).click();

    await page.getByRole("treeitem", { name: /What did you drink\?/ }).click();
    await page
      .getByRole("textbox", { name: "Question", exact: true })
      .fill("What did you drink today?");
    await page.getByLabel("Editing language").selectOption("de");
    await page
      .getByRole("textbox", { name: "drink Text in de" })
      .fill("Was haben Sie heute getrunken?");
    // The schedule form sends the revision that it read last.
    const schedules = page.waitForResponse(
      (candidate) =>
        candidate.request().method() === "GET" &&
        /\/components\/[^/]+\/schedules$/.test(candidate.url()),
    );
    const edited = zQuestionnaireComponentResponse.parse(
      await (await save("PUT")).json(),
    );
    const { questionnaire: published } = edited.data;
    expect(JSON.parse(published)).toEqual(
      JSON.parse(
        imported
          .replace('"What did you drink?"', '"What did you drink today?"')
          .replace(
            '"Was haben Sie getrunken?"',
            '"Was haben Sie heute getrunken?"',
          ),
      ),
    );
    expect(edited.administrationLanguages).toEqual(["en-US", "de"]);

    // The default schedule assigns the questionnaire once at enrollment.
    expect((await schedules).ok()).toBe(true);
    await page.getByRole("button", { name: "Add schedule" }).click();
    await page
      .getByRole("dialog", { name: "Schedule" })
      .getByRole("button", { name: "Add schedule" })
      .click();
    await expect(
      page.getByText("Schedule created", { exact: true }),
    ).toBeVisible();

    for (const language of ["American English (en-US)", "German (de)"]) {
      await page
        .getByRole("button", { name: `Approve ${language}`, exact: true })
        .click();
      await expect(
        page.getByText(`${language}: Approved`, { exact: true }),
      ).toBeVisible();
    }
    const candidate = await reviewPublicationCandidate(page);
    const response = page.waitForResponse(
      (accepted) =>
        accepted.request().method() === "POST" &&
        /\/api\/v0\/studies\/[^/]+\/publish$/.test(accepted.url()),
    );
    await page.getByRole("button", { name: "Publish v1" }).click();
    expect((await response).status()).toBe(201);
    const publication = zPublishedStudyResponse.parse(
      await (await response).json(),
    );
    expect(publication.id).toBe(candidate.id);
    expect(publication.instruments).toMatchObject([
      { componentId: edited.id, sha256: edited.sha256 },
    ]);

    // After the server restart, scripts/check-cli.py compares these values
    // and answers the questionnaire.
    const directory = process.env.TROVE_E2E_PUBLICATIONS;
    if (!directory) return;
    await mkdir(directory, { recursive: true });
    await writeFile(
      join(directory, `${testInfo.project.name}.json`),
      JSON.stringify({
        publication: (await (await response).json()) as unknown,
        draftRevision: candidate.draftRevision,
        bundleSha256: candidate.bundleSha256,
        questionnaire: published,
        consent,
      }),
    );
  });

  test("lists the blockers of a draft that cannot be published and focuses them", async ({
    researcherPage: page,
  }, testInfo) => {
    test.slow();
    const suffix = `${Date.now()}-${testInfo.project.name}`;
    const studyTitle = `Blocked E2E ${suffix}`;
    const questionnaireName = `Draft questionnaire ${suffix}`;

    await openNewStudyDialog(page);
    await page.getByLabel("Study title").fill(studyTitle);
    await page.getByRole("button", { name: "Create study" }).click();
    await expect(
      page.getByRole("button", { name: studyTitle, exact: true }),
    ).toBeVisible();
    await page.getByRole("link", { name: "Components", exact: true }).click();

    // Only an active Questionnaire can be published; a draft one is a blocker
    // whether or not the FHIR validator is reachable.
    await chooseComponentType(page, "Questionnaire");
    await page
      .getByRole("textbox", { name: /^Name\b/ })
      .fill(questionnaireName);
    await page.getByRole("tab", { name: "JSON", exact: true }).click();
    await page
      .getByRole("textbox", { name: /^FHIR questionnaire JSON\b/ })
      .fill(questionnaire.replace('"status":"active"', '"status":"draft"'));
    await page.getByRole("button", { name: "Save" }).click();
    await expect(
      page.getByRole("link", { name: questionnaireName, exact: true }),
    ).toBeVisible();

    await page.getByRole("button", { name: "Publish", exact: true }).click();
    const validationResponse = page.waitForResponse(
      (response) =>
        response.request().method() === "POST" &&
        /\/api\/v0\/studies\/[^/]+\/draft\/validations$/.test(response.url()),
    );
    await page
      .getByRole("button", { name: "Validate draft", exact: true })
      .click();
    const validated = await validationResponse;
    expect(validated.status()).toBe(200);
    const report = zStudyDraftValidation.parse(await validated.json());
    expect(report.candidate).toBeUndefined();
    expect(report.blockers.map((blocker) => blocker.rule)).toContain(
      "status-active",
    );
    expect(report.blockers.map((blocker) => blocker.rule)).toContain(
      "readiness-consent-missing",
    );

    const blockers = page.getByRole("heading", { name: "Blockers" });
    await expect(blockers).toHaveCount(1);
    await expect(blockers).toBeFocused();
    await expect(
      page.getByText("Only an active Questionnaire can be published."),
    ).toBeVisible();
    await expect(page.getByRole("button", { name: /^Publish v/ })).toHaveCount(
      0,
    );
    await page.getByRole("button", { name: /^Edit aims \(/ }).press("Enter");
    await expect(
      page.getByRole("textbox", { name: "Aims", exact: true }),
    ).toBeFocused();

    // The link also selects the document locale the finding names.
    await page
      .getByRole("button", { name: "Documents en-US", exact: true })
      .click();
    await page.getByRole("menuitem", { name: "Add locale" }).click();
    const addLocale = page.getByRole("dialog", { name: "Add a locale" });
    await addLocale
      .getByRole("textbox", { name: /^Locale code/ })
      .fill("de-DE");
    await addLocale.getByRole("button", { name: "Add locale" }).click();
    await expect(
      page.getByRole("button", { name: "Documents de-DE", exact: true }),
    ).toBeVisible();
    const openConsent = async () => {
      await page.getByRole("button", { name: "Publish", exact: true }).click();
      await page
        .getByRole("button", { name: "Validate draft", exact: true })
        .click();
      await page.getByRole("button", { name: "Open consent" }).press("Enter");
    };
    const englishConsent = page.getByRole("form", { name: "Consent (en-US)" });
    await openConsent();
    await expect(englishConsent).toBeFocused();

    // Unsaved text in another locale stays unless the researcher leaves it.
    await page
      .getByRole("button", { name: "Documents en-US", exact: true })
      .click();
    await page
      .getByRole("menuitemradio", { name: "de-DE", exact: true })
      .click();
    const title = page.getByRole("textbox", { name: /^Consent title/ });
    await title.fill("Einwilligung");
    const leave = page.getByRole("dialog", { name: "Leave this page?" });
    await openConsent();
    await leave.getByRole("button", { name: "Stay" }).click();
    await expect(
      page.getByRole("form", { name: "Consent (de-DE)" }),
    ).toBeVisible();
    await expect(title).toHaveValue("Einwilligung");
    await openConsent();
    await leave.getByRole("button", { name: "Leave anyway" }).click();
    await expect(englishConsent).toBeFocused();
    await expect(title).toHaveValue("");

    await page.goBack();
    await expect(page).toHaveURL(/\/configuration\/general/);
  });
});
