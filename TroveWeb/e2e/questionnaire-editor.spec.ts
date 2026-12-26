// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { expect, type Page, test } from "@playwright/test";
import { createServer, type ViteDevServer } from "vite";

const fixture = "/e2e/questionnaire-editor.fixture.tsx";
const studyId = "41fb8aea-302b-4657-9cb2-200000000001";
const componentId = "41fb8aea-302b-4657-9cb2-200000000002";
const componentPath = `/api/v0/studies/${studyId}/components/questionnaire/${componentId}`;
const validationPath = `/api/v0/studies/${studyId}/components/${componentId}/validations`;
const root = resolve(import.meta.dirname, "..");
const bilingual = readFileSync(
  resolve(
    root,
    "../TroveAPI/Tests/Fixtures/MultilingualQuestionnaires/bilingual-de.json",
  ),
  "utf8",
);

let server: ViteDevServer | undefined;
let origin: string;

test.beforeAll(async () => {
  server = await createServer({
    configFile: false,
    root,
    resolve: {
      alias: [
        {
          find: "@/lib/auth/AuthProvider",
          replacement: resolve(root, "e2e/fixture-auth.tsx"),
        },
        { find: "@", replacement: resolve(root, "src") },
      ],
    },
    // A separate dependency cache keeps other Vite servers from reloading this page.
    cacheDir: resolve(
      root,
      `node_modules/.vite-questionnaire-editor-${process.env.TEST_PARALLEL_INDEX ?? "0"}`,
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

const sha256 = (text: string) =>
  createHash("sha256").update(text, "utf8").digest("hex");

interface Finding {
  severity: "error" | "warning" | "information";
  source: "fhir" | "grove" | "trove";
  rule: string;
  path: string;
  message: string;
}

/**
 * Serves one questionnaire component the way the API does: a PUT stores the exact text and
 * returns its digest with a new draft revision, and validation reports the given findings for
 * the stored bytes. Every API request is recorded.
 */
const mountEditor = async (
  page: Page,
  questionnaire: string,
  findings: Finding[] = [],
) => {
  const fixtureUrl = new URL("/questionnaire-editor", origin).href;
  let revision = 1;
  const draftRevision = () =>
    `41fb8aea-302b-4657-9cb2-${String(300000000000 + revision)}`;
  const baseLanguage = (text: string) => {
    try {
      const value = JSON.parse(text) as { language?: string };
      return value.language;
    } catch {
      return undefined;
    }
  };
  let stored = questionnaire;
  const component = () => ({
    id: componentId,
    name: "Weekly check-in",
    data: { questionnaire: stored },
    language: baseLanguage(stored),
    translationLanguages: stored.includes('"valueCode": "de"') ? ["de"] : [],
    sha256: sha256(stored),
    administrationLanguages: ["en-US"],
    languageApprovals: [],
    draftRevision: draftRevision(),
  });
  const requests: string[] = [];
  const writes: string[] = [];
  const preconditions: Array<string | undefined> = [];
  const validations: string[] = [];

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
      body: `<!doctype html><html lang="en"><head><title>Questionnaire editor</title></head><body><script type="module" src="${fixture}"></script></body></html>`,
    }),
  );
  let writeReleased = Promise.resolve();
  await page.route(new URL("/api/**", origin).href, async (route) => {
    const request = route.request();
    const { pathname } = new URL(request.url());
    requests.push(`${request.method()} ${pathname}`);
    if (pathname === componentPath && request.method() === "GET")
      return route.fulfill({ json: component() });
    if (pathname === componentPath && request.method() === "PUT") {
      const precondition = request.headers()["if-match"];
      preconditions.push(precondition);
      if (precondition !== `"${draftRevision()}"`)
        return route.fulfill({
          status: 412,
          contentType: "application/problem+json",
          json: { title: "The study draft has changed", status: 412 },
        });
      const body = request.postDataJSON() as {
        data: { questionnaire: string };
      };
      await writeReleased;
      stored = body.data.questionnaire;
      writes.push(stored);
      revision += 1;
      return route.fulfill({ json: component() });
    }
    if (pathname === validationPath && request.method() === "POST") {
      validations.push(stored);
      return route.fulfill({
        json: {
          componentId,
          draftRevision: draftRevision(),
          status:
            findings.some((finding) => finding.severity === "error") ? "invalid"
            : "valid",
          sha256: sha256(stored),
          language: baseLanguage(stored),
          translationLanguages: [],
          contractVersion: "fixture",
          contractRevision: "fixture",
          executionCapability: "fixture",
          diagnostics: findings,
        },
      });
    }
    return route.fulfill({ status: 404, json: {} });
  });

  await page.goto(fixtureUrl);
  await expect(page.getByRole("tab", { name: "Items" })).toBeVisible();
  return {
    requests,
    writes,
    preconditions,
    validations,
    revision: draftRevision,
    /** Lets the next saves wait until the returned function is called. */
    holdSaves: () => {
      let release: () => void = () => undefined;
      writeReleased = new Promise((resolve) => {
        release = resolve;
      });
      return release;
    },
    stored: () => stored,
    digest: () => sha256(stored),
  };
};

const save = async (page: Page) => {
  const write = page.waitForResponse(
    (response) =>
      response.request().method() === "PUT" &&
      new URL(response.url()).pathname === componentPath,
  );
  await page.getByRole("button", { name: "Save", exact: true }).click();
  expect((await write).status()).toBe(200);
  await expect(page.getByRole("button", { name: /^Saved?$/ })).toBeDisabled();
};

const validate = async (page: Page) => {
  const response = page.waitForResponse(
    (candidate) => new URL(candidate.url()).pathname === validationPath,
  );
  await page
    .getByRole("button", { name: "Validate saved questionnaire" })
    .click();
  expect((await response).status()).toBe(200);
};

test("edits both languages of a bilingual questionnaire and saves only those changes", async ({
  page,
}) => {
  const placeholder = `${JSON.stringify({ resourceType: "Questionnaire", language: "en-US", status: "draft" }, null, 2)}\n`;
  const api = await mountEditor(page, placeholder);

  await page.getByRole("tab", { name: "JSON", exact: true }).click();
  await page
    .locator('input[type="file"][accept*="application/fhir+json"]')
    .setInputFiles({
      name: "bilingual-de.json",
      mimeType: "application/json",
      buffer: Buffer.from(bilingual),
    });
  await expect(
    page.getByRole("textbox", { name: /^FHIR questionnaire JSON\b/ }),
  ).toHaveValue(bilingual);
  const firstRevision = api.revision();
  await save(page);
  expect(api.writes).toEqual([bilingual]);
  expect(api.preconditions).toEqual([`"${firstRevision}"`]);

  // English source wording, edited in the item inspector.
  await page.getByRole("tab", { name: "Items" }).click();
  await page.getByRole("treeitem", { name: /What did you drink\?/ }).click();
  const source = page.getByRole("textbox", { name: "Question", exact: true });
  await expect(source).toHaveValue("What did you drink?");
  await source.fill("What did you drink today?");

  // German wording, edited in the translation table.
  await page.getByLabel("Editing language").selectOption("de");
  await expect(page.getByRole("tab", { name: "Translations" })).toHaveAttribute(
    "aria-selected",
    "true",
  );
  const german = page.getByRole("textbox", { name: "drink Text in de" });
  await expect(german).toHaveValue("Was haben Sie getrunken?");
  await german.fill("Was haben Sie heute getrunken?");

  const changes = page.getByRole("region", { name: "Unsaved changes" });
  await expect(changes).toContainText(
    "Changed the source text of drink: Text.",
  );
  await expect(changes).toContainText("Changed the de text of drink: Text.");
  const secondRevision = api.revision();
  await save(page);
  expect(api.preconditions).toEqual([
    `"${firstRevision}"`,
    `"${secondRevision}"`,
  ]);

  const expected = bilingual
    .replace('"What did you drink?"', '"What did you drink today?"')
    .replace('"Was haben Sie getrunken?"', '"Was haben Sie heute getrunken?"');
  expect(api.writes).toHaveLength(2);
  const saved = api.writes[1] ?? "";
  expect(JSON.parse(saved)).toEqual(JSON.parse(expected));
  // The untouched item keeps its exact text.
  const visited = bilingual.slice(
    bilingual.indexOf('{\n      "linkId": "visited"'),
    bilingual.indexOf('{\n      "linkId": "drink"'),
  );
  expect(visited).toContain('"required": true');
  expect(saved).toContain(visited);

  // The saved resource with both edits is what validation checks.
  await validate(page);
  await expect(
    page.getByRole("region", { name: "Validation result" }),
  ).toBeVisible();
  expect(api.validations.at(-1)).toBe(saved);
});

test("still asks before leaving when text was typed during the save", async ({
  page,
}) => {
  const api = await mountEditor(page, bilingual);
  await page.getByRole("treeitem", { name: /What did you drink\?/ }).click();
  const question = page.getByRole("textbox", { name: "Question", exact: true });
  await question.fill("What did you drink today?");

  const releaseSave = api.holdSaves();
  await page.getByRole("button", { name: "Save", exact: true }).click();
  await question.fill("What did you drink this morning?");
  await page.getByRole("link", { name: "Other page" }).click();
  const dialog = page.getByRole("dialog", { name: "Leave this page?" });
  await expect(dialog).toBeVisible();
  releaseSave();

  // The saved text no longer counts as a change; the text typed after it does.
  await expect(
    page.getByRole("button", {
      name: "Save",
      exact: true,
      includeHidden: true,
    }),
  ).toBeEnabled();
  expect(api.writes).toHaveLength(1);
  await expect(dialog).toBeVisible();
  await dialog.getByRole("button", { name: "Stay" }).click();
  await expect(question).toHaveValue("What did you drink this morning?");
});

test("shows a group move with unchanged linkIds before saving", async ({
  page,
}) => {
  const text = `${JSON.stringify(
    {
      resourceType: "Questionnaire",
      url: "https://example.org/fhir/Questionnaire/moves",
      version: "1.0.0",
      status: "active",
      language: "en-US",
      item: [
        {
          linkId: "first",
          type: "group",
          text: "First section",
          item: [{ linkId: "a", type: "boolean", text: "Question A" }],
        },
        {
          linkId: "second",
          type: "group",
          text: "Second section",
          item: [{ linkId: "c", type: "boolean", text: "Question C" }],
        },
      ],
    },
    null,
    2,
  )}\n`;
  const api = await mountEditor(page, text);

  await page.getByRole("treeitem", { name: /Second section/ }).click();
  await page.keyboard.press("Alt+ArrowRight");

  const changes = page.getByRole("region", { name: "Unsaved changes" });
  await expect(changes).toContainText("Moved second into first.");
  await expect(changes.getByRole("listitem")).toHaveCount(1);
  await save(page);

  const saved = JSON.parse(api.writes[0] ?? "") as {
    url: string;
    version: string;
    item: Array<{
      linkId: string;
      item: Array<{ linkId: string; item?: Array<{ linkId: string }> }>;
    }>;
  };
  expect(saved.url).toBe("https://example.org/fhir/Questionnaire/moves");
  expect(saved.version).toBe("1.0.0");
  expect(saved.item.map((item) => item.linkId)).toEqual(["first"]);
  expect(saved.item[0]?.item.map((item) => item.linkId)).toEqual([
    "a",
    "second",
  ]);
  expect(saved.item[0]?.item[1]?.item?.map((item) => item.linkId)).toEqual([
    "c",
  ]);
});

test("keeps broken references, cycles and unevaluated expressions visible while editing", async ({
  page,
}) => {
  const text = `${JSON.stringify(
    {
      resourceType: "Questionnaire",
      url: "https://example.org/fhir/Questionnaire/logic",
      version: "1.0.0",
      status: "active",
      language: "en-US",
      item: [
        { linkId: "q1", type: "boolean", text: "First question" },
        {
          linkId: "dangling",
          type: "display",
          text: "Dangling",
          enableWhen: [
            { question: "missing", operator: "=", answerBoolean: true },
          ],
        },
        {
          linkId: "a",
          type: "boolean",
          text: "A",
          enableWhen: [
            { question: "b", operator: "exists", answerBoolean: true },
          ],
        },
        {
          linkId: "b",
          type: "boolean",
          text: "B",
          enableWhen: [
            { question: "a", operator: "exists", answerBoolean: true },
          ],
        },
        {
          linkId: "gated",
          type: "display",
          text: "Gated by an expression",
          extension: [
            {
              url: "http://hl7.org/fhir/uv/sdc/StructureDefinition/sdc-questionnaire-enableWhenExpression",
              valueExpression: {
                language: "text/fhirpath",
                expression: "%resource.item.where(linkId = 'q1').answer.value",
              },
            },
          ],
        },
      ],
    },
    null,
    2,
  )}\n`;
  const findings: Finding[] = [
    {
      severity: "error",
      source: "trove",
      rule: "enable-when-question",
      path: "Questionnaire.item[1].enableWhen[0].question",
      message: "The condition refers to a question that does not exist.",
    },
    {
      severity: "error",
      source: "trove",
      rule: "dependency-cycle",
      path: "Questionnaire.item[2]",
      message: "The item's conditions depend on themselves.",
    },
    {
      severity: "warning",
      source: "trove",
      rule: "expression-not-evaluated",
      path: "Questionnaire.item[4].extension[0]",
      message: "The expression is kept but not evaluated.",
    },
  ];
  const api = await mountEditor(page, text, findings);
  const items = page.getByRole("tabpanel", { name: "Items" });
  const issues = page.locator(".anvil-side .anvil-issues");
  const result = page.getByRole("region", { name: "Validation result" });

  await validate(page);
  // The outline marks each affected item, and the issue summary opens the list.
  const outline = items.getByRole("tree");
  await expect(
    outline.getByRole("treeitem", { name: "Dangling 2 issues" }),
  ).toBeVisible();
  await expect(
    outline.getByRole("treeitem", { name: "A 1 issue" }),
  ).toBeVisible();
  await expect(
    outline.getByRole("treeitem", { name: "Gated by an expression 1 issue" }),
  ).toBeVisible();
  await items.getByRole("button", { name: "3 errors · 1 warning" }).click();
  for (const finding of findings) {
    await expect(result).toContainText(finding.message);
    await expect(result).toContainText(finding.rule);
    await expect(issues).toContainText(finding.message);
  }
  // The editor's own check reports the broken reference without the server.
  await expect(issues).toContainText("anvil.enableWhen.unknown-question");

  // An edit makes the server findings describe other bytes: they leave the page with a notice.
  await page.getByRole("treeitem", { name: /First question/ }).click();
  await page
    .getByRole("textbox", { name: "Question", exact: true })
    .fill("First question, edited");
  await expect(
    page.getByText("Save your changes to validate them."),
  ).toBeVisible();
  await expect(result).toHaveCount(0);
  await expect(
    page.getByRole("button", { name: "Validate saved questionnaire" }),
  ).toBeDisabled();
  await expect(issues).toContainText("anvil.enableWhen.unknown-question");
  await expect(
    outline.getByRole("treeitem", { name: "Dangling 1 issue" }),
  ).toBeVisible();

  await save(page);
  // Only the edited wording changed: the dangling condition, the cycle and the expression are kept.
  const original = JSON.parse(text) as { item: Array<{ text: string }> };
  const [firstItem, ...otherItems] = original.item;
  expect(JSON.parse(api.stored())).toEqual({
    ...original,
    item: [{ ...firstItem, text: "First question, edited" }, ...otherItems],
  });
  await validate(page);
  expect(api.validations).toEqual([text, api.stored()]);
  for (const finding of findings) {
    await expect(result).toContainText(finding.message);
    await expect(issues).toContainText(finding.message);
  }
});

test("previews the saved questionnaire with stable identity and digest and without hosted services", async ({
  page,
}) => {
  const api = await mountEditor(page, bilingual);
  const digest = sha256(bilingual);
  const raw = page.getByRole("textbox", { name: /^FHIR questionnaire JSON\b/ });
  await expect(page.getByText(`Saved SHA-256 ${digest}`)).toBeVisible();

  await validate(page);
  const result = page.getByRole("region", { name: "Validation result" });
  await expect(result).toBeVisible();

  await page
    .getByRole("tabpanel", { name: "Items" })
    .getByRole("button", { name: "Preview" })
    .click();
  const preview = page.locator(".anvil-preview");
  await expect(preview).toContainText("Did you visit a café this week?");
  await expect(preview).not.toContainText("What did you drink?");

  // Every control in the preview has an accessible name, and answering reveals the dependent item.
  const unnamed = await preview.evaluate((element) =>
    [...element.querySelectorAll("input, select, textarea, button")]
      .filter(
        (control) =>
          ((control as HTMLInputElement).labels?.length ?? 0) === 0 &&
          !control.hasAttribute("aria-label") &&
          !control.hasAttribute("aria-labelledby") &&
          control.textContent.trim() === "",
      )
      .map((control) => control.outerHTML),
  );
  expect(unnamed).toEqual([]);
  await preview.getByRole("radio", { name: "Yes" }).check();
  await expect(preview).toContainText("What did you drink?");
  await preview.getByRole("radio", { name: "Coffee" }).check();

  // Preview answers change neither the resource nor its digest or validation result.
  await expect(
    page.getByRole("button", { name: "Save", exact: true }),
  ).toBeDisabled();
  await expect(page.getByText(`Saved SHA-256 ${digest}`)).toBeVisible();
  await expect(result).toBeVisible();
  await page.getByRole("tab", { name: "JSON", exact: true }).click();
  await expect(raw).toHaveValue(bilingual);
  const resource = JSON.parse(await raw.inputValue()) as {
    url: string;
    version: string;
    item: Array<{ linkId: string }>;
  };
  expect(resource.url).toBe(
    "https://example.org/fhir/Questionnaire/bilingual-de",
  );
  expect(resource.version).toBe("1.0.0");
  expect(resource.item.map((item) => item.linkId)).toEqual([
    "visited",
    "drink",
  ]);
  expect(api.writes).toEqual([]);
  expect(api.digest()).toBe(digest);

  // Nothing reached inference, draft validation or publication.
  expect(api.requests).toContain(`POST ${validationPath}`);
  expect(
    api.requests.filter((request) =>
      /inference|draft\/validations|publication|publish/.test(request),
    ),
  ).toEqual([]);
});
