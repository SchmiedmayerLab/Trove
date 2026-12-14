// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { afterEach, describe, expect, it, vi } from "vitest";
import { ApiError, setAccessTokenProvider } from "../api/client";
import type { StudyOmissionPage } from "../api/generated/types.gen";
import {
  loadStudyOmissions,
  omissionKindLabel,
  streamLabel,
  studyOmissionsErrorMessage,
} from "./studyOmissions";

vi.mock("../env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

const study = "11111111-1111-4111-8111-111111111111";
const cursor = "22222222-2222-4222-8222-222222222222";
const page = {
  id: "33333333-3333-4333-8333-333333333333",
  studyId: study,
  total: 2,
  counts: [
    {
      profile: "https://example.test/StructureDefinition/heart-rate",
      sourceTypeIdentifier: "HKQuantityTypeIdentifierHeartRate",
      kind: "record-refused",
      code: "mobile-input.value-outside-domain",
      count: 2,
    },
  ],
  omissions: [
    {
      omissionId: "44444444-4444-4444-8444-444444444444",
      subject: "55555555-5555-4555-8555-555555555555",
      origin: "participant-app",
      record: {
        kind: "record-refused",
        profile: "https://example.test/StructureDefinition/heart-rate",
        sourceTypeIdentifier: "HKQuantityTypeIdentifierHeartRate",
        sourceRecord: {
          system: "https://example.test/NamingSystem/healthkit-native-record",
          value: "66666666-6666-4666-8666-666666666666",
        },
        effectiveStart: "2026-11-20T10:00:00Z",
        reasons: [
          {
            code: "mobile-input.value-outside-domain",
            location: "HKSample.value",
          },
        ],
      },
      receivedAt: "2026-11-20T10:05:00Z",
    },
  ],
  nextBefore: cursor,
};

afterEach(() => {
  setAccessTokenProvider(undefined);
  vi.unstubAllGlobals();
});

describe("study omission retrieval", () => {
  it("requests one uncached page with its cursor and limit", async () => {
    const fetch = vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
      const request = new Request(input, init);
      const url = new URL(request.url);
      expect(url.pathname).toBe(`/api/v0/studies/${study}/data/omissions`);
      expect(Object.fromEntries(url.searchParams)).toEqual({
        limit: "50",
        before: cursor,
      });
      expect(request.cache).toBe("no-store");
      expect(request.headers.get("Authorization")).toBe(
        "Bearer synthetic-token",
      );
      return Promise.resolve(Response.json(page));
    });
    vi.stubGlobal("fetch", fetch);
    setAccessTokenProvider(() => Promise.resolve("synthetic-token"));
    const result: StudyOmissionPage = await loadStudyOmissions(
      study,
      50,
      cursor,
      new AbortController().signal,
    );
    expect(fetch).toHaveBeenCalledTimes(1);
    expect(result.total).toBe(2);
    expect(result.counts[0].code).toBe("mobile-input.value-outside-domain");
    expect(result.nextBefore).toBe(cursor);
  });

  it.each([
    { ...page, studyId: cursor },
    { ...page, total: 0 },
    { ...page, omissions: [page.omissions[0], page.omissions[0]] },
    { ...page, counts: [{ ...page.counts[0], kind: "withdrawn" }] },
  ])("refuses mismatched scope, totals and page size", async (response) => {
    vi.stubGlobal("fetch", () => Promise.resolve(Response.json(response)));
    await expect(
      loadStudyOmissions(study, 1, undefined, new AbortController().signal),
    ).rejects.toThrow();
  });

  it.each([401, 403, 400, 503, 500])(
    "shows no response detail on HTTP %s",
    (status) => {
      const message = studyOmissionsErrorMessage(
        new ApiError({
          title: "synthetic-sensitive-title",
          status,
          detail: "synthetic-sensitive-detail",
        }),
      );
      expect(message).not.toContain("synthetic-sensitive");
      expect(message.length).toBeGreaterThan(0);
    },
  );

  it("labels kinds and streams without the full profile URL", () => {
    expect(omissionKindLabel("record-refused")).toBe("Record skipped");
    expect(omissionKindLabel("fields-omitted")).toBe("Fields not carried");
    expect(
      streamLabel(
        "https://example.test/StructureDefinition/heart-rate",
        "HKQuantityTypeIdentifierHeartRate",
      ),
    ).toBe("heart-rate (HKQuantityTypeIdentifierHeartRate)");
  });
});
