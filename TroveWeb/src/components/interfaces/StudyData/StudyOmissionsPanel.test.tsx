// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it, vi } from "vitest";
import type { StudyOmissionPage } from "@/lib/api/generated/types.gen";
import {
  StudyOmissionsPanel,
  StudyOmissionsTables,
} from "./StudyOmissionsPanel";

vi.mock("@/lib/env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

const study = "11111111-1111-4111-8111-111111111111";
const stream = {
  profile: "https://example.test/StructureDefinition/heart-rate",
  sourceTypeIdentifier: "HKQuantityTypeIdentifierHeartRate",
};
const empty: StudyOmissionPage = {
  id: "22222222-2222-4222-8222-222222222222",
  studyId: study,
  total: 0,
  counts: [],
  omissions: [],
};
const page: StudyOmissionPage = {
  ...empty,
  total: 1200,
  counts: [
    {
      ...stream,
      kind: "record-refused",
      code: "mobile-input.value-outside-domain",
      count: 1200,
    },
  ],
  omissions: [
    {
      omissionId: "33333333-3333-4333-8333-333333333333",
      subject: "44444444-4444-4444-8444-444444444444",
      origin: "provider-connection",
      record: {
        ...stream,
        kind: "record-refused",
        sourceRecord: {
          system: "https://example.test/NamingSystem/native-record",
          value: "source-record-1",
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
};

describe("StudyOmissionsPanel", () => {
  it("discloses nothing until the researcher loads a page", () => {
    const html = renderToStaticMarkup(<StudyOmissionsPanel studyId={study} />);
    expect(html).toContain("Load omitted records");
    expect(html).not.toContain("<table");
    expect(html).not.toContain('role="status"');
  });

  it("shows counts by reason and each entry with its record and location", () => {
    const html = renderToStaticMarkup(<StudyOmissionsTables page={page} />);
    expect(html).toContain(`Omitted records: ${(1200).toLocaleString()}.`);
    expect(html).toContain("Omitted records by stream and reason");
    expect(html).toContain("Omitted record entries");
    expect(html).toContain("heart-rate (HKQuantityTypeIdentifierHeartRate)");
    expect(html).toContain("from a provider connection");
    expect(html).toContain("HKSample.value");
    expect(html).toContain("source-record-1");
    expect(html).toContain("44444444-4444-4444-8444-444444444444");
  });

  it("states that a study has no omissions without empty tables", () => {
    const html = renderToStaticMarkup(<StudyOmissionsTables page={empty} />);
    expect(html).toContain("No records were omitted from this study.");
    expect(html).not.toContain("<table");
  });
});
