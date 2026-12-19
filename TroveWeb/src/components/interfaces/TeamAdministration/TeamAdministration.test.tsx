// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import type { UseQueryResult } from "@tanstack/react-query";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it, vi } from "vitest";
import { ApiError } from "@/lib/api/client";
import type { GroupResponse } from "@/lib/api/generated/types.gen";
import { QueryContent } from "./QueryContent";
import { manageableStudies } from "./StudyAccess";
import { teamContent } from "./teamContent";

vi.mock("@/lib/env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

const result = <T,>(state: Partial<UseQueryResult<T, unknown>>) =>
  state as UseQueryResult<T, unknown>;

const team: GroupResponse = {
  id: "8e4f3a52-62d2-4b4b-a3b6-2f1f1b0e5a01",
  name: "Example Lab",
  icon: "tree-pine",
  role: "admin",
};

describe("team administration pages", () => {
  it("render their controls for an administrator of the team only", () => {
    const render = (role: GroupResponse["role"]) =>
      renderToStaticMarkup(
        teamContent(
          result({ isPending: false, isError: false, data: { ...team, role } }),
          (data) => <p>Controls of {data.name}</p>,
        ),
      );
    expect(render("admin")).toBe("<p>Controls of Example Lab</p>");
    expect(render("researcher")).toBe(
      '<p role="alert" tabindex="-1">Only administrators of the team manage it here.</p>',
    );
  });

  it("explain a team that could not be loaded", () => {
    expect(
      renderToStaticMarkup(
        teamContent(result({ isPending: false, isError: true }), () => null),
      ),
    ).toBe('<p role="alert">The team could not be loaded.</p>');
  });
});

describe("lists read from the server", () => {
  const render = (query: UseQueryResult<string[], unknown>) =>
    renderToStaticMarkup(
      <QueryContent query={query} failure="Could not load." empty="None.">
        {(items) => (
          <ul>
            {items.map((item) => (
              <li key={item}>{item}</li>
            ))}
          </ul>
        )}
      </QueryContent>,
    );

  it("announce a refusal with the server's rule", () => {
    expect(
      render(
        result({
          isPending: false,
          isError: true,
          error: new ApiError({ title: "Forbidden", status: 403 }),
        }),
      ),
    ).toBe(
      '<p role="alert" class="text-sm">You do not have permission to do this.</p>',
    );
  });

  it("show the empty state and the items", () => {
    expect(
      render(result({ isPending: false, isError: false, data: [] })),
    ).toContain("None.");
    expect(
      render(result({ isPending: false, isError: false, data: ["Jane"] })),
    ).toBe("<ul><li>Jane</li></ul>");
  });
});

describe("study access", () => {
  const studies = [
    { id: "a", title: "Sleep", grants: [] },
    { id: "b", title: "Steps", grants: ["principal-investigator" as const] },
  ];

  it("lists every study for a team administrator", () => {
    expect(
      manageableStudies(studies, "admin").map((study) => study.id),
    ).toEqual(["a", "b"]);
  });

  it("lists only the studies a member leads as principal investigator", () => {
    expect(
      manageableStudies(studies, "researcher").map((study) => study.id),
    ).toEqual(["b"]);
  });
});
