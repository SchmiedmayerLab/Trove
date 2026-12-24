// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { readFileSync, readdirSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it } from "vitest";
import {
  isJsonObject,
  parseJson,
  reformatJson,
  replaceJsonDocument,
  serializeJson,
  splicedArray,
  withElement,
  withMember,
  type JsonObject,
} from "./json";

const fixtures = resolve(
  import.meta.dirname,
  "../../../../TroveAPI/Tests/Fixtures/MultilingualQuestionnaires",
);

describe("lossless JSON", () => {
  it("reindents nested values without changing decimal, exponent or string tokens", () => {
    expect(
      reformatJson(' {"a":[1.00000000000000001,1e400,"\\u0041",-0]} '),
    ).toBe(
      '{\n  "a": [\n    1.00000000000000001,\n    1e400,\n    "\\u0041",\n    -0\n  ]\n}',
    );
    expect(reformatJson("  1e400  ")).toBe("1e400");
  });
  it("refuses to format duplicate object members without dropping evidence", () => {
    expect(() => reformatJson('{"nested":{"a":1,"\\u0061":2}}')).toThrow(
      "Duplicate JSON object member.",
    );
  });
  it("parses like JSON.parse and rejects what it rejects", () => {
    const text =
      '{"a": [1, 2.50, -0, 1e2, "x\\u00e9"], "b": {"c": null, "d": true}}';
    expect(parseJson(text)).toEqual(JSON.parse(text));
    expect(() => parseJson("{")).toThrow(SyntaxError);
    expect(() => parseJson("[1,]")).toThrow(SyntaxError);
  });

  it("writes an untouched document as its exact text", () => {
    for (const file of readdirSync(fixtures).filter((name) =>
      name.endsWith(".json"),
    )) {
      const text = readFileSync(resolve(fixtures, file), "utf8");
      expect(replaceJsonDocument(text, parseJson(text))).toBe(text);
    }
  });

  it("keeps the text of untouched containers and number spellings next to an edit", () => {
    const text =
      '{\n"keep" : { "x":1.50 ,"y" : "caf\\u00e9" },\n"edit": {"n": 1.50, "s": "a"}\n}';
    const root = parseJson(text) as JsonObject;
    const edit = withMember(root.edit as JsonObject, "s", "b");
    const result = serializeJson(withMember(root, "edit", edit));
    expect(result).toBe(
      '{\n  "keep": { "x":1.50 ,"y" : "caf\\u00e9" },\n  "edit": {\n    "n": 1.50,\n    "s": "b"\n  }\n}',
    );
    expect(JSON.parse(result)).toEqual({
      keep: { x: 1.5, y: "café" },
      edit: { n: 1.5, s: "b" },
    });
  });

  it("places new members after a named key and removes members", () => {
    const root = parseJson('{"a": 1, "b": 2}') as JsonObject;
    expect(Object.keys(withMember(root, "_a", {}, "a"))).toEqual([
      "a",
      "_a",
      "b",
    ]);
    expect(Object.keys(withMember(root, "a", undefined))).toEqual(["b"]);
    expect(Object.keys(withMember(root, "c", 3, "missing"))).toEqual([
      "a",
      "b",
      "c",
    ]);
  });

  it("keeps number spellings of shifted array elements", () => {
    const array = parseJson("[1.0, 2.0, 3.0]") as number[];
    expect(serializeJson(splicedArray(array, 1, 1))).toBe(
      "[\n  1.0,\n  3.0\n]",
    );
    expect(serializeJson(splicedArray(array, 0, 0, 0))).toBe(
      "[\n  0,\n  1.0,\n  2.0,\n  3.0\n]",
    );
    expect(serializeJson(withElement(array, 0, 5))).toBe(
      "[\n  5,\n  2.0,\n  3.0\n]",
    );
  });

  it("does not change parsed containers in place and keeps unusual keys", () => {
    const root = parseJson('{"__proto__": {"x": 1}, "a": []}') as JsonObject;
    expect(Object.isFrozen(root)).toBe(true);
    expect(Object.keys(root)).toEqual(["__proto__", "a"]);
    const updated = withMember(root, "b", 1);
    expect(Object.keys(updated)).toEqual(["__proto__", "a", "b"]);
    expect(isJsonObject(updated.__proto__)).toBe(true);
    expect(JSON.parse(serializeJson(updated))).toEqual(
      JSON.parse('{"__proto__": {"x": 1}, "a": [], "b": 1}'),
    );
  });

  it("keeps the last of repeated keys, as JSON.parse does", () => {
    const text = '{"a": 1, "a": 2}';
    expect(parseJson(text)).toEqual(JSON.parse(text));
  });
});
