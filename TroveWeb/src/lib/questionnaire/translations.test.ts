// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it } from "vitest";
import { questionnaireChanges } from "./changes";
import { itemAt, updateItem } from "./items";
import {
  parseJson,
  replaceJsonDocument,
  withMember,
  type JsonObject,
} from "./json";
import {
  fieldTranslation,
  isMissing,
  languageDirection,
  resourceLanguages,
  textFields,
  translationProgress,
  withFieldTranslation,
} from "./translations";

const fixture = (name: string) =>
  readFileSync(
    resolve(
      import.meta.dirname,
      "../../../../TroveAPI/Tests/Fixtures/MultilingualQuestionnaires",
      name,
    ),
    "utf8",
  );

describe("translations", () => {
  it("reads and edits translations without changing other content", () => {
    const text = fixture("bilingual-ar.json");
    const root = parseJson(text) as JsonObject;
    expect(resourceLanguages(root)).toEqual(["en-US", "ar"]);
    const fields = textFields(root);
    expect(fields.map((field) => field.label)).toEqual([
      "Title",
      "Prefix",
      "Text",
      "Prefix",
      "Text",
      "Option coffee",
      "Option tea",
    ]);
    const tea = fields.at(-1);
    if (!tea) throw new Error("missing field");
    expect(fieldTranslation(root, tea, "ar")).toBe("شاي");
    expect(fieldTranslation(root, tea, "AR")).toBe("شاي");
    expect(translationProgress(root, fields, "ar")).toEqual({
      total: 7,
      translated: 7,
    });

    const edited = withFieldTranslation(root, tea, "ar", "شاي أخضر");
    const removed = withFieldTranslation(edited, tea, "ar", "");
    expect(isMissing(removed, tea, "ar")).toBe(true);
    const added = withFieldTranslation(removed, tea, "de", "Tee");
    const option = itemAt(added, [1])?.answerOption;
    expect(option).toEqual([
      expect.anything(),
      {
        valueCoding: {
          system: "urn:oid:2.25.249846150839427180313926152102489201273",
          code: "tea",
          display: "Tea",
          _display: {
            extension: [
              {
                url: "http://hl7.org/fhir/StructureDefinition/translation",
                extension: [
                  { url: "lang", valueCode: "de" },
                  { url: "content", valueString: "Tee" },
                ],
              },
            ],
          },
        },
      },
    ]);
    // Everything outside the edited option keeps its exact text.
    const written = replaceJsonDocument(text, edited);
    expect(written.split("شاي أخضر")).toHaveLength(2);
    expect(written).toContain('"title": "Weekly caf\\u00e9 check-in"');
    const firstItem = text.slice(
      text.indexOf('{\n      "linkId": "visited"'),
      text.indexOf(',\n    {\n      "linkId": "drink"'),
    );
    expect(firstItem.length).toBeGreaterThan(100);
    expect(written).toContain(firstItem);
    expect(written).toContain(
      '"meta": {\n    "profile": ["https://grovealliance.org/fhir/questionnaire/StructureDefinition/grove-questionnaire"]\n  }',
    );
  });

  it("places a new translation next to its string and has no fallback", () => {
    const root = parseJson(
      '{"resourceType": "Questionnaire", "language": "en", "item": [{"linkId": "a", "text": "Hello", "type": "display"}]}',
    ) as JsonObject;
    const [field] = textFields(root);
    const updated = withFieldTranslation(root, field, "de", "Hallo");
    const item = itemAt(updated, [0]) ?? {};
    expect(Object.keys(item)).toEqual(["linkId", "text", "_text", "type"]);
    expect(fieldTranslation(updated, field, "de")).toBe("Hallo");
    expect(fieldTranslation(updated, field, "fr")).toBeUndefined();
    expect(item.text).toBe("Hello");
  });

  it("derives the writing direction from the script", () => {
    expect(languageDirection("ar")).toBe("rtl");
    expect(languageDirection("he")).toBe("rtl");
    expect(languageDirection("fa-IR")).toBe("rtl");
    expect(languageDirection("az-Arab")).toBe("rtl");
    expect(languageDirection("de")).toBe("ltr");
    expect(languageDirection("zh-Hant")).toBe("ltr");
    expect(languageDirection("not a tag")).toBe("ltr");
  });
});

describe("unsaved changes", () => {
  it("separates wording from structure and conditions", () => {
    const root = parseJson(fixture("bilingual-de.json")) as JsonObject;
    const [, , text] = textFields(root);
    let edited = withFieldTranslation(root, text, "de", "Neu");
    edited = updateItem(edited, [0], (item) =>
      withMember(item, "text", "Changed"),
    );
    expect(questionnaireChanges(root, edited)).toEqual({
      wording: [
        "Changed the source text of visited: Text.",
        "Changed the de text of visited: Text.",
      ],
      structure: [],
    });
    const restructured = updateItem(edited, [1], (item) =>
      withMember(item, "enableWhen", undefined),
    );
    expect(questionnaireChanges(root, restructured).structure).toEqual([
      "Changed conditions of drink.",
    ]);
  });
});
