// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { itemFhirPath } from "@schmiedmayerlab/anvil-core";
import {
  isJsonObject,
  withElement,
  withMember,
  type JsonObject,
  type JsonValue,
} from "./json";

/**
 * The position of an item as the index at each nesting level: `[4, 1]` is
 * `Questionnaire.item[4].item[1]`.
 */
export type ItemPosition = readonly number[];

export interface FlatItem {
  position: ItemPosition;
  item: JsonObject;
  /** FHIRPath of the item, as findings and the scenario operation name it. */
  path: string;
  parent?: ItemPosition;
}

/** The children as stored, including entries that are not objects, which keep their position. */
const childEntries = (node: JsonObject): JsonValue[] =>
  Array.isArray(node.item) ? node.item : [];

export const stringMember = (
  object: JsonObject,
  key: string,
): string | undefined => {
  const value = object[key];
  return typeof value === "string" ? value : undefined;
};

export const linkIdOf = (item: JsonObject): string | undefined =>
  stringMember(item, "linkId");

/** Every item in document order with its position. Entries that are not objects are skipped. */
export const flattenItems = (root: JsonObject): FlatItem[] => {
  const result: FlatItem[] = [];
  const visit = (node: JsonObject, parent: ItemPosition | undefined) => {
    childEntries(node).forEach((entry, index) => {
      if (!isJsonObject(entry)) return;
      const position = [...(parent ?? []), index];
      result.push({
        position,
        item: entry,
        path: itemFhirPath(position),
        parent,
      });
      visit(entry, position);
    });
  };
  visit(root, undefined);
  return result;
};

export const itemAt = (
  root: JsonObject,
  position: ItemPosition,
): JsonObject | undefined => {
  let node: JsonObject | undefined = root;
  for (const index of position) {
    const entry: JsonValue | undefined = node && childEntries(node)[index];
    node = isJsonObject(entry) ? entry : undefined;
  }
  return node;
};

/** Replaces the item at `position` with what `change` returns. */
export const updateItem = (
  root: JsonObject,
  position: ItemPosition,
  change: (item: JsonObject) => JsonObject,
): JsonObject => {
  if (position.length === 0) return change(root);
  const [index, ...rest] = position as [number, ...number[]];
  const entries = childEntries(root);
  const entry = entries[index];
  if (!isJsonObject(entry)) return root;
  return withMember(
    root,
    "item",
    withElement(entries, index, updateItem(entry, rest, change)),
  );
};
