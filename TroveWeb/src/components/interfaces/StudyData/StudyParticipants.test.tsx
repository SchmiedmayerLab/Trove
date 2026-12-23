// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import type { ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it, vi } from "vitest";
import { StudyParticipants } from "./StudyParticipants";

const session = vi.hoisted(
  (): { access: boolean | undefined; enabled: unknown[] } => ({
    access: undefined,
    enabled: [],
  }),
);
vi.mock("@schmiedmayerlab/grove-design-system", () => ({
  Button: ({
    children,
    disabled,
  }: {
    children: ReactNode;
    disabled?: boolean;
  }) => (
    <button type="button" disabled={disabled}>
      {children}
    </button>
  ),
  DataTable: ({ loading }: { loading: boolean }) =>
    loading ? "table loading" : "table ready",
}));
vi.mock("@tanstack/react-query", () => ({
  useQuery: (options: { enabled?: unknown }) => {
    session.enabled.push(options.enabled);
    return { data: undefined, isLoading: false, isError: false };
  },
}));
vi.mock("@/lib/queries/enrollment", () => ({
  enrollmentListQueryOptions: () => ({}),
}));
vi.mock("@/lib/studyEditAccess", () => ({
  useStudyDataAccess: () => session.access,
}));
vi.mock("@/components/interfaces/StudyData/ParticipantStatusPanel", () => ({
  ParticipantStatusPanel: () => null,
}));
vi.mock("@/components/ui/RouteHeader", () => ({ RouteHeader: () => null }));
vi.mock("@/utils/cn", () => ({ cn: (...names: string[]) => names.join(" ") }));
vi.mock("@/components/ui/Card", () => ({
  Card: ({ children }: { children: unknown }) => children,
}));

const render = (access: boolean | undefined) => {
  session.access = access;
  session.enabled = [];
  return renderToStaticMarkup(
    <StudyParticipants groupId="group" studyId="study" />,
  );
};

describe("study participants", () => {
  it("shows a loading list while the grants load and does not request it", () => {
    const html = render(undefined);
    expect(html).toContain("table loading");
    expect(html).toContain(
      '<button type="button" disabled="">Participant status</button>',
    );
    expect(session.enabled).toEqual([false]);
  });
  it("names the grant without data access and does not request the list", () => {
    const html = render(false);
    expect(html).toContain(
      "data-reader, data-exporter or principal-investigator",
    );
    expect(html).not.toContain("table");
    expect(session.enabled).toEqual([false]);
  });
  it("requests the list with a data grant", () => {
    const html = render(true);
    expect(html).toContain("table ready");
    expect(html).toContain('<button type="button">Participant status</button>');
    expect(session.enabled).toEqual([true]);
  });
});
