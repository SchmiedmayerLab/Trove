// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { describe, expect, it, vi } from "vitest";
import { zFrozenExportRequest } from "@/lib/api/generated/zod.gen";
import {
  confirmExportCapture,
  type ExportScopeDraft,
  exportCaptureRequest,
  fullExportScope,
  validateExportScope,
} from "./frozenExportScope";

const profile = "https://example.test/StructureDefinition/HeartRate";
const idA = "a0000000-0000-4000-8000-000000000000";
const idB = "b0000000-0000-4000-8000-000000000000";
const draft = (
  overrides: Partial<ExportScopeDraft> = {},
): ExportScopeDraft => ({
  tasksAndQuestionnaires: true,
  clinicalDocuments: true,
  measurements: "all",
  selectors: [],
  start: "",
  end: "",
  subjects: "",
  excludeAllSubjects: false,
  ...overrides,
});
const scope = (overrides?: Partial<ExportScopeDraft>) => {
  const result = validateExportScope(draft(overrides));
  if (!("scope" in result)) throw new Error(result.message);
  return result.scope;
};

describe("frozen export scope", () => {
  it("defaults to every eligible record and lets categories be disabled independently", () => {
    expect(scope()).toEqual(fullExportScope);
    expect(
      scope({ measurements: "none", tasksAndQuestionnaires: false }),
    ).toEqual({
      allMeasurements: false,
      tasksAndQuestionnaires: false,
      clinicalDocuments: true,
    });
  });

  it("preserves exact profile and token text and drops duplicate and covered selectors", () => {
    const selectors = [
      { id: 0, profile, token: "Source " },
      { id: 1, profile, token: "source" },
      { id: 2, profile, token: "source" },
      { id: 3, profile: profile + "%2f", token: "other" },
      { id: 4, profile: profile + "%2f", token: "" },
    ];
    const result = scope({ measurements: "selected", selectors });
    expect(result.measurementTypes).toEqual([
      { profile, sourceTypeIdentifier: "Source " },
      { profile, sourceTypeIdentifier: "source" },
      { profile: profile + "%2f" },
    ]);
    expect(
      zFrozenExportRequest.parse(
        exportCaptureRequest(undefined, "current", result),
      ).scope,
    ).toEqual(result);
    expect(scope({ measurements: "all", selectors })).toEqual(fullExportScope);
  });

  it("orders tokens by UTF-8 bytes and keeps canonically equivalent spellings distinct", () => {
    const tokens = ["\u{10000}", "\uE000", "é", "e\u0301"];
    expect(
      scope({
        measurements: "selected",
        selectors: tokens.map((token, id) => ({ id, profile, token })),
      }).measurementTypes,
    ).toEqual(
      ["e\u0301", "é", "\uE000", "\u{10000}"].map((sourceTypeIdentifier) => ({
        profile,
        sourceTypeIdentifier,
      })),
    );
  });

  it.each([
    "relative/path",
    " https://example.test",
    profile + "%xy",
    profile + " ",
    profile + "é",
    profile + "/".repeat(512),
  ])("rejects invalid or oversized profile %s", (invalid) => {
    expect(
      validateExportScope(
        draft({
          measurements: "selected",
          selectors: [{ id: 42, profile: invalid, token: "" }],
        }),
      ),
    ).toMatchObject({ field: "profile-42" });
  });

  it("rejects empty and oversized selected lists and checks token length in UTF-8", () => {
    expect(
      validateExportScope(draft({ measurements: "selected" })),
    ).toMatchObject({
      field: "measurements",
    });
    expect(
      validateExportScope(
        draft({
          measurements: "selected",
          selectors: Array.from({ length: 257 }, (_, id) => ({
            id,
            profile,
            token: "",
          })),
        }),
      ),
    ).toMatchObject({ field: "measurements" });
    for (const token of ["é".repeat(129), "bad\0token", "\ud800"]) {
      expect(
        validateExportScope(
          draft({
            measurements: "selected",
            selectors: [{ id: 0, profile, token }],
          }),
        ),
      ).toMatchObject({ field: "token-0" });
    }
  });

  it("canonicalizes valid offsets without losing fractional precision", () => {
    expect(scope({ start: "2026-12-01T09:30:00.123456-08:00" }).start).toBe(
      "2026-12-01T17:30:00.123456Z",
    );
    expect(scope({ end: "2026-12-01T09:30:00+02:00" }).end).toBe(
      "2026-12-01T07:30:00.000000Z",
    );
    expect(
      scope({
        start: "2026-12-01T17:30:00.123455Z",
        end: "2026-12-01T17:30:00.123456Z",
      }).end,
    ).toBe("2026-12-01T17:30:00.123456Z");
  });

  it("rejects bounds that change when Swift rounds microseconds from 2001", () => {
    for (const field of ["start", "end"] as const) {
      const result = validateExportScope(
        draft({ [field]: "2500-01-01T00:00:00.000001Z" }),
      );
      expect(result).toMatchObject({ field });
      expect("message" in result && result.message).toContain("microsecond");
    }
    expect(scope({ start: "2500-01-01T00:00:00.000002Z" }).start).toBe(
      "2500-01-01T00:00:00.000002Z",
    );
    expect(scope({ start: "2250-01-01T00:00:00.000001Z" }).start).toBe(
      "2250-01-01T00:00:00.000001Z",
    );
    expect(scope({ start: "2000-12-31T23:59:59.999999Z" }).start).toBe(
      "2000-12-31T23:59:59.999999Z",
    );
  });

  it.each([
    "2026-12-01T09:30:00",
    "2026-02-29T09:30:00Z",
    "2026-12-01T09:30:00.1234567Z",
    "0001-01-01T00:00:00+01:00",
    "1582-10-10T00:00:00Z",
  ])("rejects invalid timestamp %s", (start) =>
    expect(validateExportScope(draft({ start }))).toMatchObject({
      field: "start",
    }),
  );

  it("rejects ranges that are reversed or equal after offset normalization", () => {
    const start = "2026-12-01T01:00:00+01:00";
    for (const end of ["2026-12-01T00:00:00Z", "2026-11-30T23:59:59.999999Z"]) {
      expect(validateExportScope(draft({ start, end }))).toMatchObject({
        field: "end",
      });
    }
  });

  it("normalizes subject UUIDs and rejects invalid or oversized lists", () => {
    expect(
      scope({ subjects: `${idB.toUpperCase()}\n${idA}\n${idB}` }).subjectIds,
    ).toEqual([idA, idB]);
    expect(scope({ subjects: "\n " }).subjectIds).toBeUndefined();
    for (const subjects of ["invalid", Array(1001).fill(idA).join("\n")]) {
      expect(validateExportScope(draft({ subjects }))).toMatchObject({
        field: "subjects",
      });
    }
  });

  it("sends an empty subject list only when all study subjects are excluded", () => {
    expect(
      scope({ subjects: idA, excludeAllSubjects: true }).subjectIds,
    ).toEqual([]);
    expect(scope().subjectIds).toBeUndefined();
  });

  it("keeps the original request for a retry and rotates it for a changed scope or versions", () => {
    const newId = vi.fn(() => crypto.randomUUID());
    const selectors = [
      { id: 0, profile, token: "" },
      { id: 1, profile, token: "covered" },
    ];
    const original = exportCaptureRequest(
      undefined,
      "current",
      scope({
        measurements: "selected",
        selectors,
        subjects: `${idA}\n${idB}`,
        start: "2026-12-01T08:00:00-08:00",
      }),
      newId,
    );
    const equivalent = scope({
      measurements: "selected",
      selectors: [selectors[0]],
      subjects: `${idB}\n${idA.toUpperCase()}\n${idB}`,
      start: "2026-12-01T16:00:00.000Z",
    });
    expect(exportCaptureRequest(original, "current", equivalent, newId)).toBe(
      original,
    );
    expect(newId).toHaveBeenCalledTimes(1);
    expect(
      exportCaptureRequest(
        original,
        "current",
        {
          ...equivalent,
          measurementTypes: [{ profile, sourceTypeIdentifier: "covered" }],
        },
        newId,
      ).requestId,
    ).not.toBe(original.requestId);
    expect(
      exportCaptureRequest(original, "history", equivalent, newId).requestId,
    ).not.toBe(original.requestId);
  });
});

describe("frozen export capture confirmation", () => {
  const queued = {
    id: idA,
    studyId: idB,
    capturedAt: "2026-12-01T18:00:00.000000Z",
    status: "queued",
    outputCount: 0,
    versions: "current",
    codebook: [],
    exclusions: [],
  };
  const selection = {
    tasksAndQuestionnaires: false,
    allMeasurements: false,
    clinicalDocuments: true,
    measurementTypes: [
      { profile, sourceTypeIdentifier: "A" },
      { profile, sourceTypeIdentifier: "B" },
    ],
    start: "2026-12-01T17:30:00.123456Z",
    subjectIds: [idA, idB],
  };
  const request = exportCaptureRequest(
    undefined,
    "current",
    selection,
    () => idA,
  );

  it("accepts equivalent ordering, UUID casing, and timestamp spelling", () => {
    const response = {
      ...queued,
      scope: {
        ...selection,
        measurementTypes: [...selection.measurementTypes].reverse(),
        subjectIds: [idB, idA.toUpperCase()],
      },
    };
    expect(confirmExportCapture(response, request).id).toBe(idA);
    expect(
      confirmExportCapture(
        {
          ...response,
          scope: { ...response.scope, start: "2026-12-01T17:30:00.100000Z" },
        },
        {
          ...request,
          scope: { ...selection, start: "2026-12-01T17:30:00.1Z" },
        },
      ).id,
    ).toBe(idA);
  });

  it("rejects mismatched or missing version, restricted scope, or changed selectors and bounds", () => {
    for (const mismatch of [
      { versions: undefined, scope: selection },
      { versions: "history", scope: selection },
      { scope: undefined },
      { scope: { ...selection, tasksAndQuestionnaires: true } },
      { scope: { ...selection, start: "2026-12-01T17:30:00.123457Z" } },
      { scope: { ...selection, measurementTypes: [{ profile }] } },
      { scope: { ...selection, subjectIds: [idA] } },
    ]) {
      expect(() =>
        confirmExportCapture({ ...queued, ...mismatch }, request),
      ).toThrow();
    }
  });

  it("accepts a legacy scope omission for full capture and keeps none distinct from all", () => {
    const full = { ...request, scope: fullExportScope };
    const none = { ...request, scope: { ...fullExportScope, subjectIds: [] } };
    expect(confirmExportCapture(queued, full).id).toBe(idA);
    expect(() => confirmExportCapture(queued, none)).toThrow();
    expect(
      confirmExportCapture({ ...queued, scope: none.scope }, none).id,
    ).toBe(idA);
  });
});
