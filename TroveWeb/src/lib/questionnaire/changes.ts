// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { flattenItems, linkIdOf, type FlatItem } from "./items";
import { isJsonObject, type JsonObject, type JsonValue } from "./json";
import {
  fieldTranslation,
  resourceLanguages,
  textFields,
  type TextField,
} from "./translations";

/** Unsaved changes, with wording separate from structure and conditions. */
export interface QuestionnaireChanges {
  wording: string[];
  structure: string[];
}

/** Members that hold displayed wording or its translations; every other member is structure. */
const wordingKeys = new Set([
  "text",
  "_text",
  "prefix",
  "_prefix",
  "display",
  "_display",
  "_valueString",
  "title",
  "_title",
  "description",
  "_description",
]);

/** The value with wording members removed, for comparing structure. */
// JSON values include containers and primitives.
// eslint-disable-next-line sonarjs/function-return-type
const structureOf = (value: JsonValue, nested: boolean): JsonValue => {
  if (Array.isArray(value)) {
    return value.map((element) => structureOf(element, nested));
  }
  if (!isJsonObject(value)) return value;
  return Object.fromEntries(
    Object.entries(value)
      .filter(([key]) => !wordingKeys.has(key) && (nested || key !== "item"))
      .map(([key, member]) => [key, structureOf(member, true)]),
  );
};

const sameJson = (left: JsonValue, right: JsonValue) =>
  JSON.stringify(left) === JSON.stringify(right);

const fieldKey = (field: TextField) =>
  [field.linkId ?? "", field.key, field.option ?? ""].join(":");

const placeOf = (entry: FlatItem, root: JsonObject) => {
  const parent =
    entry.parent &&
    flattenItems(root).find(
      (other) => other.position.join(".") === entry.parent?.join("."),
    );
  return {
    parent: parent ? linkIdOf(parent.item) : undefined,
    index: entry.position.at(-1) ?? 0,
  };
};

const resourceStructure = (root: JsonObject) => {
  const copy: JsonObject = { ...root };
  delete copy.item;
  return structureOf(copy, true);
};

const changedItemMembers = (before: JsonObject, after: JsonObject) => {
  const changed = ["type", "required", "repeats", "readOnly"].filter(
    (key) => !sameJson(before[key] ?? null, after[key] ?? null),
  );
  if (
    !sameJson(before.enableWhen ?? null, after.enableWhen ?? null) ||
    !sameJson(before.enableBehavior ?? null, after.enableBehavior ?? null)
  ) {
    changed.push("conditions");
  }
  if (
    !sameJson(
      structureOf(before.answerOption ?? null, true),
      structureOf(after.answerOption ?? null, true),
    )
  ) {
    changed.push("answer options");
  }
  return changed.length > 0 ? changed.join(", ") : "other content";
};

const structureChanges = (saved: JsonObject, edited: JsonObject) => {
  const structure: string[] = [];
  const savedItems = new Map(
    flattenItems(saved).map((entry) => [linkIdOf(entry.item), entry]),
  );
  const editedItems = new Map(
    flattenItems(edited).map((entry) => [linkIdOf(entry.item), entry]),
  );

  if (!sameJson(resourceStructure(saved), resourceStructure(edited))) {
    structure.push("Questionnaire details other than the wording changed.");
  }

  for (const [linkId, entry] of editedItems) {
    const name = linkId ?? entry.path;
    const before = savedItems.get(linkId);
    if (!before) {
      structure.push(`Added ${name}.`);
      continue;
    }
    const beforePlace = placeOf(before, saved);
    const afterPlace = placeOf(entry, edited);
    if (beforePlace.parent !== afterPlace.parent) {
      const destination = afterPlace.parent ?? "the top level";
      const preposition = afterPlace.parent ? "into" : "to";
      structure.push(`Moved ${name} ${preposition} ${destination}.`);
    } else if (beforePlace.index !== afterPlace.index) {
      structure.push(`Reordered ${name}.`);
    }
    if (
      !sameJson(structureOf(before.item, false), structureOf(entry.item, false))
    ) {
      structure.push(
        `Changed ${changedItemMembers(before.item, entry.item)} of ${name}.`,
      );
    }
  }
  for (const [linkId, entry] of savedItems) {
    if (!editedItems.has(linkId))
      structure.push(`Removed ${linkId ?? entry.path}.`);
  }

  return structure;
};

const wordingChanges = (saved: JsonObject, edited: JsonObject) => {
  const wording: string[] = [];
  const languages = [
    ...new Set([...resourceLanguages(saved), ...resourceLanguages(edited)]),
  ];
  const savedFields = new Map(
    textFields(saved).map((field) => [fieldKey(field), field]),
  );
  for (const field of textFields(edited)) {
    const before = savedFields.get(fieldKey(field));
    if (!before) continue;
    const name = field.linkId ? `${field.linkId}: ` : "";
    const label = `${name}${field.label}`;
    if (before.source !== field.source) {
      wording.push(`Changed the source text of ${label}.`);
    }
    for (const language of languages) {
      if (
        (fieldTranslation(saved, before, language) ?? "") !==
        (fieldTranslation(edited, field, language) ?? "")
      ) {
        wording.push(`Changed the ${language} text of ${label}.`);
      }
    }
  }
  return wording;
};

/** Compares the saved resource with the edited one, naming items by linkId. */
export const questionnaireChanges = (
  saved: JsonObject,
  edited: JsonObject,
): QuestionnaireChanges => ({
  wording: wordingChanges(saved, edited),
  structure: structureChanges(saved, edited),
});
