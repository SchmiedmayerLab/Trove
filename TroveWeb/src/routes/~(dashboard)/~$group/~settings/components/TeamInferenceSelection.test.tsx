// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it, vi } from "vitest";
import type { readTeamInferenceSelection } from "./teamInferenceCommand";
import { TeamInferenceSelection } from "./TeamInferenceSelection";

vi.mock("@/lib/env", () => ({
  env: { VITE_API_BASE_PATH: "https://team.example.test" },
}));

type Eligible = Extract<
  Awaited<ReturnType<typeof readTeamInferenceSelection>>,
  { availability: "eligible" }
>;

const uuid = (suffix: number) => `41fb8aea-302b-4657-9cb2-10000000000${suffix}`;
const active = { id: uuid(3), versionId: uuid(4), label: "Platform grant" };
const route = {
  routeId: "fixture",
  routeGeneration: "4",
  evidenceSHA256: "a".repeat(64),
  model: "Fixture",
};

const renderSelection = (change: Partial<Eligible>) => {
  const data: Eligible = {
    availability: "eligible",
    label: "Fixture connection",
    choices: [active],
    epoch: undefined,
    selected: undefined,
    supportsTeamOwnedCredential: true,
    teamKeyVersion: undefined,
    ...change,
  };
  const queryClient = new QueryClient({
    defaultOptions: { queries: { initialData: data, staleTime: Infinity } },
  });
  const apiSession = new AbortController().signal;
  const session = AbortSignal.any([apiSession, new AbortController().signal]);
  return renderToStaticMarkup(
    <QueryClientProvider client={queryClient}>
      <TeamInferenceSelection
        groupId={uuid(1)}
        connectionId={uuid(2)}
        route={route}
        apiSession={apiSession}
        session={session}
        onDenied={vi.fn()}
        saving={false}
        setSaving={vi.fn()}
        checkingRoutes={false}
        canSubmit={() => true}
        refreshRoutes={vi.fn()}
      />
    </QueryClientProvider>,
  );
};

describe("TeamInferenceSelection", () => {
  it("offers the team-owned action alongside active choices while an assignment is selected", () => {
    const markup = renderSelection({
      epoch: uuid(5),
      selected: { ...active, versionId: uuid(6) },
    });
    expect(markup).toContain("Save credential selection");
    expect(markup).toContain("Use team-owned credential");
    expect(markup).not.toContain('type="password"');
  });

  it.each([undefined, active])(
    "offers only assignment actions without team custody",
    (selected) => {
      const markup = renderSelection({
        supportsTeamOwnedCredential: false,
        epoch: uuid(5),
        selected,
      });
      expect(markup).toContain("Assigned key");
      expect(markup).not.toContain("Use team-owned credential");
      expect(markup).not.toContain('type="password"');
      if (selected) expect(markup).toContain("Selected assigned key");
    },
  );

  it("asks for explicit team-owned selection when an epoch exists without a visible pin or key", () => {
    const markup = renderSelection({ epoch: uuid(5) });
    expect(markup).toContain("Use team-owned credential");
    expect(markup).not.toContain('type="password"');
  });

  it.each([
    { epoch: undefined, teamKeyVersion: undefined, action: "Install API key" },
    { epoch: uuid(5), teamKeyVersion: uuid(6), action: "Replace API key" },
  ])(
    "shows $action in a separate form alongside available platform grants",
    ({ epoch, teamKeyVersion, action }) => {
      const markup = renderSelection({ epoch, teamKeyVersion });
      const forms = markup.match(/<form\b.*?<\/form>/g);
      expect(forms).toHaveLength(2);
      expect(forms?.[0]).toContain("Save credential selection");
      expect(forms?.[1]).toContain('type="password"');
      expect(forms?.[1]).toContain(action);
    },
  );
});
