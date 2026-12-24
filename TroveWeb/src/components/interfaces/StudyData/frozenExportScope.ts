// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { z } from "zod";
import type {
  FrozenExportMeasurementType,
  FrozenExportRequest,
  FrozenExportScope,
  StudyDataVersions,
} from "@/lib/api/generated/types.gen";
import {
  zFrozenExport,
  zFrozenExportMeasurementType,
  zStudyDataVersions,
} from "@/lib/api/generated/zod.gen";
import type { ExportManifest } from "@/lib/api/studyExportTransport";

export const maxMeasurementSelectors = 256;
const maxSubjects = 1000;
const utf8 = new TextEncoder();

export const fullExportScope: FrozenExportScope = {
  tasksAndQuestionnaires: true,
  allMeasurements: true,
  clinicalDocuments: true,
};

export interface ExportScopeDraft {
  tasksAndQuestionnaires: boolean;
  clinicalDocuments: boolean;
  measurements: "all" | "none" | "selected";
  selectors: Array<{ id: number; profile: string; token: string }>;
  start: string;
  end: string;
  subjects: string;
  excludeAllSubjects: boolean;
}

const timestamp = z.iso.datetime({ offset: true });
const timestampParts =
  /^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d{1,6}))?(Z|[+-]\d{2}:\d{2})$/u;

const utcTimestamp = (input: string) => {
  const parts = timestampParts.exec(input);
  if (!parts || input.startsWith("0000") || !timestamp.safeParse(input).success)
    return undefined;
  const [, whole, fraction = "", offset] = parts;
  const absolute = new Date(whole + offset);
  if (!Number.isFinite(absolute.valueOf())) return undefined;
  const utc = absolute.toISOString();
  if (utc.length !== 24 || utc.startsWith("0000")) return undefined;
  // Foundation's Gregorian cutover moves dates in this gap forward by ten days.
  if (utc >= "1582-10-05" && utc < "1582-10-15") return undefined;
  return utc.slice(0, 19) + "." + fraction.padEnd(6, "0") + "Z";
};

const swiftReferenceTime = Date.UTC(2001, 0, 1);
const microsPerSecond = 1_000_000;

// Swift rounds ties away from zero, including for dates before its reference epoch.
const roundMicroseconds = (value: number) => {
  const magnitude = Math.abs(value);
  const whole = Math.floor(magnitude);
  return Math.sign(value) * (whole + Number(magnitude - whole >= 0.5));
};

const keepsMicroseconds = (utc: string) => {
  let seconds =
    (Date.parse(utc.slice(0, 19) + "Z") - swiftReferenceTime) / 1000;
  // Before the cutover Foundation uses Julian days and JavaScript uses Gregorian days.
  if (utc < "1582-10-15") {
    const year = Number(utc.slice(0, 4)) - Number(utc.slice(5, 7) < "03");
    seconds += (Math.floor(year / 100) - Math.floor(year / 400) - 2) * 86_400;
  }
  const fraction = Number(utc.slice(20, 26));
  const expected = BigInt(seconds) * BigInt(microsPerSecond) + BigInt(fraction);
  // TroveDateTranscoder rounds the parsed Date and reconstructs a Date before encoding.
  const decoded = roundMicroseconds(
    (seconds + fraction / microsPerSecond) * microsPerSecond,
  );
  const encoded = roundMicroseconds(
    (decoded / microsPerSecond) * microsPerSecond,
  );
  return BigInt(decoded) === expected && BigInt(encoded) === expected;
};

// Preserve the spelling used in the study data. URL parsing can rewrite it.
const uriCharacters =
  /^[a-z][a-z0-9+.-]*:(?:[a-z0-9._~:/?#[\]@!$&'()*+,;=-]|%[\da-f]{2})*$/i;
const subjectId = z.uuid();

interface ScopeError {
  field: string;
  message: string;
}
type ScopeValidation = { scope: FrozenExportScope } | ScopeError;

// The server compares the UTF-8 bytes of both selector keys.
const utf8Order = (left: string, right: string) => {
  const leftBytes = utf8.encode(left);
  const rightBytes = utf8.encode(right);
  for (
    let index = 0;
    index < Math.min(leftBytes.length, rightBytes.length);
    index++
  ) {
    const difference = leftBytes[index] - rightBytes[index];
    if (difference) return difference;
  }
  return leftBytes.length - rightBytes.length;
};

const normalizeSelectors = (selectors: FrozenExportMeasurementType[] = []) => {
  const profiles = new Map<string, Set<string>>();
  for (const { profile, sourceTypeIdentifier = "" } of selectors) {
    const tokens = profiles.get(profile) ?? new Set<string>();
    tokens.add(sourceTypeIdentifier);
    profiles.set(profile, tokens);
  }

  const normalized: FrozenExportMeasurementType[] = [];
  for (const [profile, tokens] of [...profiles].sort(([left], [right]) =>
    utf8Order(left, right),
  )) {
    if (tokens.has("")) normalized.push({ profile });
    else
      for (const sourceTypeIdentifier of [...tokens].sort(utf8Order))
        normalized.push({ profile, sourceTypeIdentifier });
  }
  return normalized;
};

const normalizeSubjects = (ids: string[]) =>
  [...new Set(ids.map((id) => id.toLowerCase()))].sort(utf8Order);

const validateSelectors = (
  rows: ExportScopeDraft["selectors"],
): { selectors: FrozenExportMeasurementType[] } | ScopeError => {
  if (!rows.length || rows.length > maxMeasurementSelectors)
    return {
      field: "measurements",
      message: "Add between 1 and 256 measurement selectors.",
    };

  for (const [index, { id, profile, token }] of rows.entries()) {
    if (
      profile !== profile.trim() ||
      !uriCharacters.test(profile) ||
      utf8.encode(profile).length > 512 ||
      !zFrozenExportMeasurementType.shape.profile.safeParse(profile).success
    ) {
      return {
        field: `profile-${id}`,
        message: `Enter an absolute profile URL of at most 512 bytes for measurement ${index + 1}.`,
      };
    }
    if (
      token.includes("\0") ||
      utf8.encode(token).length > 256 ||
      /[\uD800-\uDFFF]/u.test(token)
    ) {
      return {
        field: `token-${id}`,
        message: `Enter a valid source token of at most 256 bytes for measurement ${index + 1}.`,
      };
    }
  }

  return {
    selectors: normalizeSelectors(
      rows.map(({ profile, token }) => ({
        profile,
        sourceTypeIdentifier: token || undefined,
      })),
    ),
  };
};

export const validateExportScope = (
  draft: ExportScopeDraft,
): ScopeValidation => {
  const scope: FrozenExportScope = {
    tasksAndQuestionnaires: draft.tasksAndQuestionnaires,
    allMeasurements: draft.measurements === "all",
    clinicalDocuments: draft.clinicalDocuments,
  };

  if (draft.measurements === "selected") {
    const result = validateSelectors(draft.selectors);
    if ("field" in result) return result;
    scope.measurementTypes = result.selectors;
  }

  for (const field of ["start", "end"] as const) {
    const entered = draft[field].trim();
    if (!entered) continue;
    const value = utcTimestamp(entered);
    if (value === undefined) {
      return {
        field,
        message: `Enter a valid ${field} timestamp with a time zone and up to six fractional digits.`,
      };
    }
    if (!keepsMicroseconds(value)) {
      return {
        field,
        message: `The server cannot preserve this ${field} timestamp at microsecond precision. Use a less precise timestamp.`,
      };
    }
    scope[field] = value;
  }
  if (scope.start && scope.end && scope.start >= scope.end)
    return {
      field: "end",
      message: "The end timestamp must follow the start timestamp.",
    };

  const ids = draft.subjects.trim().split(/\s+/u).filter(Boolean);
  if (draft.excludeAllSubjects) {
    scope.subjectIds = [];
  } else if (ids.length) {
    if (
      ids.length > maxSubjects ||
      ids.some((id) => !subjectId.safeParse(id).success)
    ) {
      return {
        field: "subjects",
        message: "Enter up to 1,000 study-scoped subject UUIDs, one per line.",
      };
    }
    scope.subjectIds = normalizeSubjects(ids);
  }

  return { scope };
};

const sameTimestamp = (left?: string, right?: string) => {
  if (left === right) return true;
  if (left === undefined || right === undefined) return false;
  const normalized = utcTimestamp(left);
  return normalized !== undefined && normalized === utcTimestamp(right);
};

const sameScope = (
  left: FrozenExportScope = fullExportScope,
  right: FrozenExportScope = fullExportScope,
) =>
  left.tasksAndQuestionnaires === right.tasksAndQuestionnaires &&
  left.allMeasurements === right.allMeasurements &&
  left.clinicalDocuments === right.clinicalDocuments &&
  sameTimestamp(left.start, right.start) &&
  sameTimestamp(left.end, right.end) &&
  JSON.stringify(normalizeSelectors(left.measurementTypes)) ===
    JSON.stringify(normalizeSelectors(right.measurementTypes)) &&
  JSON.stringify(left.subjectIds && normalizeSubjects(left.subjectIds)) ===
    JSON.stringify(right.subjectIds && normalizeSubjects(right.subjectIds));

const captureManifest = zFrozenExport
  .extend({
    versions: zStudyDataVersions.unwrap(),
    byteCount: z.union([z.int(), z.bigint()]).optional(),
  })
  .refine((job) => job.status !== "ready" || job.preparation === undefined);

export const parseExportManifest = (response: unknown) =>
  captureManifest.parse(
    typeof response === "string" ?
      JSON.parse(response, exactByteCount)
    : response,
  );

// Use the original integer token when ordinary JSON decoding would round it.
const exactByteCount = (
  key: string,
  value: unknown,
  context?: { source?: string },
): unknown => {
  if (
    key === "byteCount" &&
    typeof value === "number" &&
    !Number.isSafeInteger(value)
  ) {
    if (!context?.source || !/^[1-9]\d{0,18}$/.test(context.source))
      throw new Error("Cannot read the exact archive size.");
    return BigInt(context.source);
  }
  return value;
};

export const confirmExportCapture = (
  response: unknown,
  request: Pick<FrozenExportRequest, "versions" | "scope">,
): ExportManifest => {
  const manifest = parseExportManifest(response);
  if (
    manifest.versions !== request.versions ||
    !sameScope(manifest.scope, request.scope)
  ) {
    throw new Error("The server returned a different export selection.");
  }
  return manifest;
};

export const exportCaptureRequest = (
  previous: FrozenExportRequest | undefined,
  versions: StudyDataVersions,
  scope: FrozenExportScope,
  newId = () => crypto.randomUUID(),
): FrozenExportRequest =>
  previous?.versions === versions && sameScope(previous.scope, scope) ?
    previous
  : { requestId: newId(), versions, scope };
