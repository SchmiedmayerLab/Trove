// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

/**
 * JSON that keeps the exact text of everything an edit does not touch.
 *
 * `parseJson` records the source text of every object and array it creates. An edit replaces only
 * the containers on the path to the change, so `serializeJson` writes every untouched container as
 * its original text: formatting, escapes and number spellings such as `1.50` stay as they were.
 * Changed containers are written with two-space indentation; their unchanged strings and numbers
 * keep their spelling.
 */

export interface JsonObject {
  [key: string]: JsonValue;
}
export type JsonValue =
  null | boolean | number | string | JsonValue[] | JsonObject;

const sources = new WeakMap<object, string>();
/** The source text of strings, numbers and literals that are members of a container, by key or index. */
const primitiveSources = new WeakMap<object, Map<string, string>>();

/** Sets an own property, also for keys such as `__proto__`. */
const define = (object: JsonObject, key: string, value: JsonValue) => {
  Object.defineProperty(object, key, {
    value,
    enumerable: true,
    writable: true,
    configurable: true,
  });
};

export const isJsonObject = (value: unknown): value is JsonObject =>
  typeof value === "object" && value !== null && !Array.isArray(value);

type JsonRange = [start: number, end: number];
type MemberRanges = WeakMap<object, Map<string, JsonRange>>;

class Reader {
  position = 0;
  constructor(
    readonly text: string,
    private readonly rejectDuplicateKeys = false,
    private readonly memberRanges?: MemberRanges,
  ) {}

  skipWhitespace() {
    while (/[\t\n\r ]/.test(this.text[this.position] ?? "")) this.position++;
  }

  // A JSON value can be a container or any JSON primitive.
  // eslint-disable-next-line sonarjs/function-return-type
  value(): JsonValue {
    this.skipWhitespace();
    const start = this.position;
    const character = this.text[start];
    if (character === "{") return this.object(start);
    if (character === "[") return this.array(start);
    if (character === '"') return this.string();
    if (this.text.startsWith("true", start)) return this.literal(4, true);
    if (this.text.startsWith("false", start)) return this.literal(5, false);
    if (this.text.startsWith("null", start)) return this.literal(4, null);
    return this.number();
  }

  private number(): number {
    const pattern = /-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?/y;
    pattern.lastIndex = this.position;
    const text = pattern.exec(this.text)?.[0] ?? "";
    this.position += text.length;
    return Number(text);
  }

  private literal<Value>(length: number, value: Value): Value {
    this.position += length;
    return value;
  }

  private string(): string {
    const start = this.position;
    this.position++;
    while (this.text[this.position] !== '"') {
      if (this.text[this.position] === "\\") this.position++;
      this.position++;
    }
    this.position++;
    return JSON.parse(this.text.slice(start, this.position)) as string;
  }

  private member(container: object, key: string): JsonValue {
    this.skipWhitespace();
    const start = this.position;
    const value = this.value();
    if (this.memberRanges) {
      let members = this.memberRanges.get(container);
      if (!members) {
        members = new Map();
        this.memberRanges.set(container, members);
      }
      members.set(key, [start, this.position]);
    }
    if (value === null || typeof value !== "object") {
      let spellings = primitiveSources.get(container);
      if (!spellings) {
        spellings = new Map();
        primitiveSources.set(container, spellings);
      }
      spellings.set(key, this.text.slice(start, this.position));
    }
    return value;
  }

  private object(start: number): JsonObject {
    const result: JsonObject = {};
    this.position++;
    this.skipWhitespace();
    while (this.text[this.position] !== "}") {
      this.skipWhitespace();
      const key = this.string();
      this.skipWhitespace();
      this.position++; // :
      if (this.rejectDuplicateKeys && Object.hasOwn(result, key)) {
        throw new SyntaxError("Duplicate JSON object member.");
      }
      define(result, key, this.member(result, key));
      this.skipWhitespace();
      if (this.text[this.position] === ",") this.position++;
      this.skipWhitespace();
    }
    this.position++;
    sources.set(result, this.text.slice(start, this.position));
    // Parsed containers stand for their source text, so they are never changed in place.
    return Object.freeze(result);
  }

  private array(start: number): JsonValue[] {
    const result: JsonValue[] = [];
    this.position++;
    this.skipWhitespace();
    while (this.text[this.position] !== "]") {
      result.push(this.member(result, String(result.length)));
      this.skipWhitespace();
      if (this.text[this.position] === ",") this.position++;
      this.skipWhitespace();
    }
    this.position++;
    sources.set(result, this.text.slice(start, this.position));
    return Object.freeze(result) as JsonValue[];
  }
}

/** Parses JSON text; throws a `SyntaxError` for text that `JSON.parse` rejects. */
export const parseJson = (
  text: string,
  { rejectDuplicateKeys = false } = {},
): JsonValue => {
  JSON.parse(text);
  return new Reader(text, rejectDuplicateKeys).value();
};

/** Index the exact value ranges of an unambiguous JSON document. */
export const jsonValueLocations = (text: string) => {
  JSON.parse(text);
  const ranges: MemberRanges = new WeakMap();
  const reader = new Reader(text, true, ranges);
  reader.skipWhitespace();
  const start = reader.position;
  const root = reader.value();
  const rootRange: JsonRange = [start, reader.position];
  return (path: ReadonlyArray<string | number>): JsonRange | undefined => {
    let value: JsonValue | undefined = root;
    let range = rootRange;
    for (const step of path) {
      if (!value || typeof value !== "object") return undefined;
      const target = ranges.get(value)?.get(String(step));
      if (!target) return undefined;
      range = target;
      if (Array.isArray(value)) {
        value = typeof step === "number" ? value.at(step) : undefined;
      } else {
        value = typeof step === "string" ? value[step] : undefined;
      }
      if (value === undefined) return undefined;
    }
    return range;
  };
};

const serializeMember = (
  container: object,
  key: string,
  value: JsonValue,
  depth: number,
  retainLayout: boolean,
): string => {
  if (value === null || typeof value !== "object") {
    const spelling = primitiveSources.get(container)?.get(key);
    if (spelling !== undefined && Object.is(JSON.parse(spelling), value)) {
      return spelling;
    }
  }
  return serialize(value, depth, retainLayout);
};

const serialize = (
  value: JsonValue,
  depth: number,
  retainLayout = true,
): string => {
  if (value === null || typeof value !== "object") {
    if (typeof value === "number" && !Number.isFinite(value)) return "null";
    return JSON.stringify(value);
  }
  const source = retainLayout ? sources.get(value) : undefined;
  if (source !== undefined) return source;
  const inner = "  ".repeat(depth + 1);
  const outer = "  ".repeat(depth);
  if (Array.isArray(value)) {
    if (value.length === 0) return "[]";
    const elements = value.map(
      (element, index) =>
        inner +
        serializeMember(value, String(index), element, depth + 1, retainLayout),
    );
    return `[\n${elements.join(",\n")}\n${outer}]`;
  }
  const keys = Object.keys(value);
  if (keys.length === 0) return "{}";
  const members = keys.map(
    (key) =>
      `${inner}${JSON.stringify(key)}: ${serializeMember(value, key, value[key] ?? null, depth + 1, retainLayout)}`,
  );
  return `{\n${members.join(",\n")}\n${outer}}`;
};

/** Writes a value, keeping the original text of every container that was parsed and not replaced. */
export const serializeJson = (value: JsonValue): string => serialize(value, 0);

/** Reindents a JSON document without rounding its numbers or rewriting value escapes. */
export const reformatJson = (text: string): string => {
  const value = parseJson(text, { rejectDuplicateKeys: true });
  return value !== null && typeof value === "object" ?
      serialize(value, 0, false)
    : text.trim();
};

/**
 * Writes an edited document in place of `original`, keeping the whitespace before and after the
 * root value.
 */
export const replaceJsonDocument = (
  original: string,
  value: JsonValue,
): string => {
  const leading = /^\s*/.exec(original)?.[0] ?? "";
  const trailing = original.slice(original.trimEnd().length);
  return leading + serializeJson(value) + trailing;
};

const copySpellings = (
  from: object,
  to: object,
  rename: (key: string) => string | undefined = (key) => key,
) => {
  const spellings = primitiveSources.get(from);
  if (!spellings) return;
  const copied = new Map<string, string>();
  for (const [key, spelling] of spellings) {
    const renamed = rename(key);
    if (renamed !== undefined) copied.set(renamed, spelling);
  }
  primitiveSources.set(to, copied);
};

/**
 * A copy of `object` with `key` set to `value`, or removed when `value` is `undefined`. A new key
 * is placed after `after` when that key exists, otherwise at the end.
 */
export const withMember = (
  object: JsonObject,
  key: string,
  value: JsonValue | undefined,
  after?: string,
): JsonObject => {
  const result: JsonObject = {};
  const isNew = !Object.hasOwn(object, key);
  const placeAfter =
    isNew && after !== undefined && Object.hasOwn(object, after);
  for (const existing of Object.keys(object)) {
    if (existing === key) {
      if (value !== undefined) define(result, key, value);
    } else {
      define(result, existing, object[existing] ?? null);
    }
    if (placeAfter && existing === after && value !== undefined) {
      define(result, key, value);
    }
  }
  if (isNew && !placeAfter && value !== undefined) define(result, key, value);
  copySpellings(object, result, (member) =>
    member === key ? undefined : member,
  );
  return result;
};

/** A copy of `array` with the element at `index` replaced. */
export const withElement = (
  array: JsonValue[],
  index: number,
  value: JsonValue,
): JsonValue[] => {
  const result = array.slice();
  result[index] = value;
  copySpellings(array, result, (member) =>
    member === String(index) ? undefined : member,
  );
  return result;
};

/** A copy of `array` with `count` elements removed at `index` and `inserted` placed there. */
export const splicedArray = (
  array: JsonValue[],
  index: number,
  count: number,
  ...inserted: JsonValue[]
): JsonValue[] => {
  const result = array.slice();
  result.splice(index, count, ...inserted);
  copySpellings(array, result, (member) => {
    const position = Number(member);
    if (position < index) return member;
    if (position < index + count) return undefined;
    return String(position - count + inserted.length);
  });
  return result;
};
