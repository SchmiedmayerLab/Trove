// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import {
  createEditorStore,
  flattenItems as editorItems,
  indentItem,
} from "@schmiedmayerlab/anvil-core";
import { describe, expect, it } from "vitest";
import { questionnaireChanges } from "./changes";
import { flattenItems, linkIdOf } from "./items";
import { parseJson, type JsonObject } from "./json";

const questionnaire = (items: JsonObject[]): JsonObject => ({
  resourceType: "Questionnaire",
  url: "https://example.org/fhir/Questionnaire/moves",
  version: "1.0.0",
  status: "active",
  language: "en",
  item: items,
});
const question = (linkId: string): JsonObject => ({
  linkId,
  type: "boolean",
  text: linkId,
});
const group = (linkId: string, items: JsonObject[]): JsonObject => ({
  linkId,
  type: "group",
  text: linkId,
  item: items,
});
const linkIds = (root: JsonObject) =>
  flattenItems(root)
    .map((entry) => linkIdOf(entry.item) ?? "")
    .sort((left, right) => left.localeCompare(right));

describe("group moves", () => {
  const saved = questionnaire([
    group("first", [question("a"), question("b")]),
    group("second", [question("c")]),
  ]);

  it("reports a question moved into another group", () => {
    const edited = questionnaire([
      group("first", [question("b")]),
      group("second", [question("c"), question("a")]),
    ]);
    // b moves from index 1 to index 0 of its unchanged parent, which is reported as a reorder.
    expect(questionnaireChanges(saved, edited)).toEqual({
      wording: [],
      structure: ["Reordered b.", "Moved a into second."],
    });
  });

  it("reports a whole group moved into another group and to the top level", () => {
    const nested = questionnaire([
      group("second", [
        question("c"),
        group("first", [question("a"), question("b")]),
      ]),
    ]);
    expect(questionnaireChanges(saved, nested)).toEqual({
      wording: [],
      structure: ["Reordered second.", "Moved first into second."],
    });
    expect(questionnaireChanges(nested, saved)).toEqual({
      wording: [],
      structure: ["Moved first to the top level.", "Reordered second."],
    });
  });

  it("reports reordered groups without a wording change", () => {
    const reordered = questionnaire([
      group("second", [question("c")]),
      group("first", [question("a"), question("b")]),
    ]);
    expect(questionnaireChanges(saved, reordered)).toEqual({
      wording: [],
      structure: ["Reordered second.", "Reordered first."],
    });
  });

  it("keeps linkIds, canonical and version when the editor store nests a group", () => {
    const text = `${JSON.stringify(saved, null, 2)}\n`;
    const store = createEditorStore(text);
    const second = store
      .getState()
      .document.items.find((item) => item.data.linkId === "second");
    if (!second) throw new Error("The fixture has a second group.");
    // The outline's "Nest in item above" (Alt+Right) applies this update.
    store.update((document) => {
      indentItem(document, second.uid);
    });
    const edited = parseJson(store.text()) as JsonObject;

    expect(
      editorItems(store.getState().document.items).map(
        (item) => item.data.linkId,
      ),
    ).toEqual(["first", "a", "b", "second", "c"]);
    expect(linkIds(edited)).toEqual(linkIds(saved));
    expect(edited.url).toBe(saved.url);
    expect(edited.version).toBe(saved.version);
    expect(questionnaireChanges(saved, edited)).toEqual({
      wording: [],
      structure: ["Moved second into first."],
    });
  });
});
