// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it, vi } from "vitest";
import type { StudyResponse } from "@/lib/api/generated/types.gen";
import { EnrollmentCard } from "./EnrollmentCard";

const session = vi.hoisted(
  (): { access: boolean | undefined; enabled: unknown[] } => ({
    access: false,
    enabled: [],
  }),
);
vi.mock("@tanstack/react-router", () => ({
  useParams: () => ({ group: "group", study: "study" }),
}));
vi.mock("@tanstack/react-query", () => ({
  useQuery: (options: { enabled?: unknown }) => {
    session.enabled.push(options.enabled);
    return { data: undefined };
  },
}));
vi.mock("@/lib/queries/invitationCode", () => ({
  invitationCodeListQueryOptions: () => ({}),
}));
vi.mock("@/lib/studyEditAccess", () => ({
  useStudyEditAccess: () => session.access,
}));
vi.mock("@/components/interfaces/StudyEditAccess/StudyEditAccess", () => ({
  StudyEditOnly: () => null,
}));
vi.mock("@/components/ui/EditButton", () => ({ EditButtonLink: () => null }));
vi.mock("@/components/interfaces/KeyValueCard", () => ({
  KeyValueCard: () => null,
}));
vi.mock("@/components/interfaces/CriteriaTreeBuilder", () => ({
  CriteriaDisplay: () => null,
}));

const study = {
  enrollmentConditions: "requiresInvitationCode",
} as StudyResponse;

describe("enrollment summary", () => {
  it("requests invitation codes only with edit access", () => {
    for (const [access, expected] of [
      [false, false],
      [undefined, false],
      [true, true],
    ] as const) {
      session.access = access;
      session.enabled = [];
      renderToStaticMarkup(<EnrollmentCard study={study} />);
      expect(session.enabled).toEqual([expected]);
    }
  });
});
