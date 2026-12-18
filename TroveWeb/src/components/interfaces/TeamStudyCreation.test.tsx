// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it, vi } from "vitest";
import { TeamStudyCreation } from "./TeamStudyCreation";

const session = vi.hoisted(
  (): { team: { id: string; role: string } | undefined } => ({
    team: undefined,
  }),
);
vi.mock("@schmiedmayerlab/grove-design-system", () => ({
  Button: ({ children }: { children: unknown }) => children,
}));
vi.mock("@tanstack/react-query", () => ({
  useQuery: () => ({ data: session.team }),
}));
vi.mock("@/lib/queries/group", () => ({
  groupRetrieveQueryOptions: () => ({}),
}));
vi.mock("@/components/interfaces/NewStudyDialog", () => ({
  NewStudyDialog: ({ children }: { children: unknown }) => children,
}));

const render = () => renderToStaticMarkup(<TeamStudyCreation groupId="team" />);

describe("creating a team's first study", () => {
  it("offers creation to team administrators only", () => {
    session.team = { id: "team", role: "admin" };
    expect(render()).toContain("Create study");
    session.team = { id: "team", role: "researcher" };
    expect(render()).not.toContain("Create study");
    expect(render()).toContain("An administrator of the team creates");
  });
  it("shows nothing until the team loads", () => {
    session.team = undefined;
    expect(render()).toBe("");
    session.team = { id: "other", role: "admin" };
    expect(render()).toBe("");
  });
});
