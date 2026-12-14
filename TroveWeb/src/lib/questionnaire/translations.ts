// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import {
  flattenItems,
  itemAt,
  linkIdOf,
  stringMember,
  updateItem,
  type ItemPosition,
} from "./items";
import {
  isJsonObject,
  splicedArray,
  withElement,
  withMember,
  type JsonObject,
  type JsonValue,
} from "./json";

export const translationUrl =
  "http://hl7.org/fhir/StructureDefinition/translation";

/** Compares language tags as BCP 47 does: without regard to case. */
export const sameLanguage = (left: string, right: string) =>
  left.toLowerCase() === right.toLowerCase();

const translationParts = (extension: JsonValue) => {
  if (!isJsonObject(extension) || extension.url !== translationUrl) {
    return undefined;
  }
  const parts = Array.isArray(extension.extension) ? extension.extension : [];
  const part = (url: string) =>
    parts.find((entry) => isJsonObject(entry) && entry.url === url) as
      JsonObject | undefined;
  const lang = part("lang");
  const content = part("content");
  return {
    lang: lang && stringMember(lang, "valueCode"),
    content: content && stringMember(content, "valueString"),
  };
};

/** The translation of the string `key` of `object` into `language`, as written. */
export const translationOf = (
  object: JsonObject,
  key: string,
  language: string,
): string | undefined => {
  const element = object[`_${key}`];
  if (!isJsonObject(element) || !Array.isArray(element.extension)) {
    return undefined;
  }
  for (const extension of element.extension) {
    const parts = translationParts(extension);
    if (parts?.lang !== undefined && sameLanguage(parts.lang, language)) {
      return parts.content;
    }
  }
  return undefined;
};

const translationExtension = (
  language: string,
  content: string,
): JsonObject => ({
  url: translationUrl,
  extension: [
    { url: "lang", valueCode: language },
    { url: "content", valueString: content },
  ],
});

/**
 * Sets the translation of the string `key` of `object` into `language`; an empty `content`
 * removes it. Other extensions and members of the `_key` element stay as they are.
 */
export const withTranslation = (
  object: JsonObject,
  key: string,
  language: string,
  content: string,
): JsonObject => {
  const elementKey = `_${key}`;
  const element = isJsonObject(object[elementKey]) ? object[elementKey] : {};
  const extensions = Array.isArray(element.extension) ? element.extension : [];
  const index = extensions.findIndex((extension) => {
    const lang = translationParts(extension)?.lang;
    return lang !== undefined && sameLanguage(lang, language);
  });
  let updated: JsonValue[];
  if (content === "") {
    updated = index < 0 ? extensions : splicedArray(extensions, index, 1);
  } else if (index < 0) {
    updated = splicedArray(
      extensions,
      extensions.length,
      0,
      translationExtension(language, content),
    );
  } else {
    const existing = extensions[index] as JsonObject;
    const parts = Array.isArray(existing.extension) ? existing.extension : [];
    const contentIndex = parts.findIndex(
      (part) => isJsonObject(part) && part.url === "content",
    );
    const contentPart = { url: "content", valueString: content };
    updated = withElement(
      extensions,
      index,
      withMember(
        existing,
        "extension",
        contentIndex < 0 ?
          splicedArray(parts, parts.length, 0, contentPart)
        : withElement(
            parts,
            contentIndex,
            withMember(
              parts[contentIndex] as JsonObject,
              "valueString",
              content,
            ),
          ),
      ),
    );
  }
  const nextElement = withMember(
    element,
    "extension",
    updated.length > 0 ? updated : undefined,
  );
  return withMember(
    object,
    elementKey,
    Object.keys(nextElement).length > 0 ? nextElement : undefined,
    key,
  );
};

/** One displayed string that a translation can carry. */
export interface TextField {
  /** Stable within one resource version, for list keys. */
  id: string;
  /** What the string is, for example "Question text" or "Option coffee". */
  label: string;
  /** The item the string belongs to; omitted for strings of the resource itself. */
  item?: ItemPosition;
  linkId?: string;
  /** Position of the answer option, for option displays. */
  option?: number;
  /** The member holding the string: `text`, `prefix`, `display` or `valueString`. */
  key: string;
  source: string;
}

const optionField = (
  option: JsonObject,
): { object: JsonObject; key: string; code: string } | undefined => {
  if (isJsonObject(option.valueCoding)) {
    const display = stringMember(option.valueCoding, "display");
    if (display === undefined) return undefined;
    return {
      object: option.valueCoding,
      key: "display",
      code: stringMember(option.valueCoding, "code") ?? display,
    };
  }
  const value = stringMember(option, "valueString");
  return value === undefined ? undefined : (
      { object: option, key: "valueString", code: value }
    );
};

const options = (item: JsonObject): JsonValue[] =>
  Array.isArray(item.answerOption) ? item.answerOption : [];

/**
 * Every displayed string that translations apply to and that the editor shows: the title and
 * description, and each item's prefix, text and answer option displays, in document order.
 */
export const textFields = (root: JsonObject): TextField[] => {
  const fields: TextField[] = [];
  for (const key of ["title", "description"]) {
    const source = stringMember(root, key);
    if (source !== undefined) {
      fields.push({
        id: key,
        label: key === "title" ? "Title" : "Description",
        key,
        source,
      });
    }
  }
  for (const { position, item } of flattenItems(root)) {
    const linkId = linkIdOf(item);
    const base = { item: position, linkId };
    for (const key of ["prefix", "text"]) {
      const source = stringMember(item, key);
      if (source !== undefined) {
        fields.push({
          ...base,
          id: `${position.join(".")}:${key}`,
          label: key === "text" ? "Text" : "Prefix",
          key,
          source,
        });
      }
    }
    options(item).forEach((option, index) => {
      if (!isJsonObject(option)) return;
      const field = optionField(option);
      if (!field) return;
      fields.push({
        ...base,
        id: `${position.join(".")}:option:${index}`,
        label: `Option ${field.code}`,
        option: index,
        key: field.key,
        source: stringMember(field.object, field.key) ?? "",
      });
    });
  }
  return fields;
};

/** The object that holds the string of `field`. */
const holderOf = (root: JsonObject, field: TextField) => {
  if (!field.item) return root;
  const item = itemAt(root, field.item);
  if (!item || field.option === undefined) return item;
  const option = options(item)[field.option];
  if (!isJsonObject(option)) return undefined;
  return field.key === "display" && isJsonObject(option.valueCoding) ?
      option.valueCoding
    : option;
};

export const fieldTranslation = (
  root: JsonObject,
  field: TextField,
  language: string,
): string | undefined => {
  const holder = holderOf(root, field);
  return holder && translationOf(holder, field.key, language);
};

/** Sets the translation of one field; an empty `content` removes it. */
export const withFieldTranslation = (
  root: JsonObject,
  field: TextField,
  language: string,
  content: string,
): JsonObject => {
  const change = (holder: JsonObject) =>
    withTranslation(holder, field.key, language, content);
  if (!field.item) return change(root);
  return updateItem(root, field.item, (item) => {
    if (field.option === undefined) return change(item);
    const list = options(item);
    const option = list[field.option];
    if (!isJsonObject(option)) return item;
    const updated =
      field.key === "display" && isJsonObject(option.valueCoding) ?
        withMember(option, "valueCoding", change(option.valueCoding))
      : change(option);
    return withMember(
      item,
      "answerOption",
      withElement(list, field.option, updated),
    );
  });
};

/** Whether the field has source text but no translation into `language`. */
export const isMissing = (
  root: JsonObject,
  field: TextField,
  language: string,
): boolean =>
  field.source.trim() !== "" &&
  !(fieldTranslation(root, field, language)?.trim() ?? "");

/** Every language the resource names: its source language first, then translations, sorted. */
export const resourceLanguages = (root: JsonObject): string[] => {
  const found = new Map<string, string>();
  const visit = (value: JsonValue) => {
    if (Array.isArray(value)) {
      value.forEach(visit);
    } else if (isJsonObject(value)) {
      const lang = translationParts(value)?.lang;
      if (lang !== undefined && !found.has(lang.toLowerCase())) {
        found.set(lang.toLowerCase(), lang);
      }
      Object.values(value).forEach(visit);
    }
  };
  visit(root);
  const source = stringMember(root, "language");
  if (source !== undefined) found.delete(source.toLowerCase());
  const translations = [...found.values()].sort(
    (left, right) => Number(left > right) - Number(left < right),
  );
  return source === undefined ? translations : [source, ...translations];
};

/** Counts the fields with source text and those translated into `language`. */
export const translationProgress = (
  root: JsonObject,
  fields: TextField[],
  language: string,
) => {
  const withSource = fields.filter((field) => field.source.trim() !== "");
  return {
    total: withSource.length,
    translated: withSource.filter((field) => !isMissing(root, field, language))
      .length,
  };
};

const rtlScripts = new Set([
  "Adlm",
  "Arab",
  "Hebr",
  "Mand",
  "Mend",
  "Nkoo",
  "Rohg",
  "Samr",
  "Syrc",
  "Thaa",
  "Yezi",
]);

/** The writing direction of a language tag, from its script or the language's likely script. */
export const languageDirection = (tag: string | undefined): "ltr" | "rtl" => {
  if (!tag) return "ltr";
  try {
    const locale = new Intl.Locale(tag);
    const script = locale.script ?? locale.maximize().script;
    return script && rtlScripts.has(script) ? "rtl" : "ltr";
  } catch {
    return "ltr";
  }
};
