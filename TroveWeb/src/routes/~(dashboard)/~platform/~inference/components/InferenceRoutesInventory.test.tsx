// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import type { MouseEvent } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { afterEach, describe, expect, it, vi } from "vitest";
import { apiSessionSignal, setAccessTokenProvider } from "@/lib/api/client";
import { listPlatformInferenceRoutesOptions } from "@/lib/api/generated/@tanstack/react-query.gen";
import type {
  PlatformInferenceDefaultTeamPage,
  PlatformInferenceRoutes,
} from "@/lib/api/generated/types.gen";
import { InferenceRoutesInventory } from "./InferenceRoutesInventory";
import { defaultTeamsQueryKey } from "./PlatformDefaultTeamEligibility";

vi.mock("@/lib/env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

const { actions } = vi.hoisted(() => ({
  actions: new Map<string, () => void>(),
}));

// Capture eligibility row actions during rendering while keeping the real
// buttons, query and mutation implementations.
vi.mock("@schmiedmayerlab/grove-design-system", async (importOriginal) => {
  const designSystem =
    await importOriginal<
      typeof import("@schmiedmayerlab/grove-design-system")
    >();
  return {
    ...designSystem,
    Button: (props: React.ComponentProps<typeof designSystem.Button>) => {
      const { "aria-label": label, onClick } = props;
      if (label && onClick) {
        actions.set(label, () => onClick({} as MouseEvent<HTMLButtonElement>));
      }
      return <designSystem.Button {...props} />;
    },
  };
});

const route = {
  routeId: "synthetic-route",
  model: "test-model",
  active: true,
  routeGeneration: "9007199254740993",
  routeRevision: "reviewed-revision",
  evidenceSHA256: "a".repeat(64),
} satisfies PlatformInferenceRoutes["routes"][number];
const inactiveRoute = { ...route, routeId: "inactive-route", active: false };
const defaultSettings = {
  revision: "c4997b39-7d38-4096-8377-958525af029c",
} satisfies PlatformInferenceRoutes["defaultSettings"];

const selectedInventory = {
  routes: [route],
  defaultSettings: {
    ...defaultSettings,
    selection: {
      routeId: route.routeId,
      routeGeneration: route.routeGeneration,
    },
  },
} satisfies PlatformInferenceRoutes;

const teamKey = [...defaultTeamsQueryKey, defaultSettings.revision, undefined];
const team = {
  groupId: "c4997b39-7d38-4096-8377-958525af029e",
  name: "Alpha",
  grantSequence: "9007199254740993",
  eligible: false,
};
const teamPage = {
  defaultRevision: defaultSettings.revision,
  teams: [team],
} satisfies PlatformInferenceDefaultTeamPage;

const options = listPlatformInferenceRoutesOptions({ cache: "no-store" });

const queryClient = () =>
  new QueryClient({
    defaultOptions: {
      queries: { retry: false, refetchOnMount: false, retryOnMount: false },
    },
  });

const render = (client: QueryClient, onAccessDenied = vi.fn()) =>
  renderToStaticMarkup(
    <QueryClientProvider client={client}>
      <InferenceRoutesInventory
        onRosterConflict={vi.fn()}
        session={apiSessionSignal()}
        onAccessDenied={onAccessDenied}
      />
    </QueryClientProvider>,
  );

const mountTeamAction = (eligible = false, onAccessDenied = vi.fn()) => {
  const client = queryClient();
  client.setQueryData(options.queryKey, selectedInventory);
  client.setQueryData(teamKey, {
    ...teamPage,
    teams: [{ ...team, eligible }],
  });
  render(client, onAccessDenied);
  const action = actions.get(
    `${eligible ? "Revoke" : "Grant"} eligibility for Alpha`,
  );
  if (!action) throw new Error("Team row action is unavailable");
  return { client, action };
};

const respond = (status: number, body: unknown) => {
  const fetch = vi.fn((_request: Request) =>
    Promise.resolve(Response.json(body, { status })),
  );
  vi.stubGlobal("fetch", fetch);
  setAccessTokenProvider(() => Promise.resolve("synthetic-access-token"));
  return fetch;
};

afterEach(() => {
  actions.clear();
  setAccessTokenProvider(undefined);
  vi.unstubAllGlobals();
});

describe("InferenceRoutesInventory", () => {
  it("announces loading before the first response", () => {
    expect(render(queryClient())).toContain(
      '<p role="status">Loading inference routes…</p>',
    );
  });

  it("renders the exact reviewed identifiers and both registration states from the inventory GET", async () => {
    const fetch = respond(200, {
      routes: [route, inactiveRoute],
      defaultSettings,
    });
    const client = queryClient();
    await client.query(options);
    expect(fetch).toHaveBeenCalledWith(
      expect.objectContaining({
        url: "https://api.example.test/api/v0/platform/inference/routes",
        method: "GET",
        cache: "no-store",
      }),
    );

    const markup = render(client);
    expect(markup).toContain('role="list" aria-label="Inference routes"');
    expect(markup.match(/<li /g)).toHaveLength(2);
    for (const label of [
      "Route ID",
      "Model",
      "Registration status",
      "Generation",
      "Revision",
      "Evidence SHA-256",
    ]) {
      expect(markup).toContain(`<dt>${label}</dt>`);
    }
    for (const value of [
      route.routeId,
      route.model,
      route.routeGeneration,
      route.routeRevision,
      route.evidenceSHA256,
      "inactive-route",
      "Active",
      "Inactive",
    ]) {
      expect(markup).toContain(`>${value}<`);
    }
    expect(markup).toContain("No platform default is selected.");
    expect(markup).not.toContain("Team eligibility");
    expect(markup.match(/<button/g)).toHaveLength(1);
    expect(markup).toContain(`aria-label="Set as default (${route.routeId})"`);
  });

  it("announces a successful empty inventory", async () => {
    respond(200, { routes: [], defaultSettings });
    const client = queryClient();
    await client.query(options);
    expect(render(client)).toContain(
      '<p role="status">No inference routes are configured.</p>',
    );
  });

  it("shows an inactive exact default while offering the active route", async () => {
    respond(200, {
      routes: [route, inactiveRoute],
      defaultSettings: {
        ...defaultSettings,
        selection: {
          routeId: inactiveRoute.routeId,
          routeGeneration: inactiveRoute.routeGeneration,
        },
      },
    });
    const client = queryClient();
    await client.query(options);
    const markup = render(client);
    const summary = markup.slice(
      markup.indexOf("<section"),
      markup.indexOf("</section>"),
    );
    expect(summary).toContain(`>${inactiveRoute.routeId}<`);
    expect(summary).toContain(`>${inactiveRoute.routeGeneration}<`);
    expect(summary).toContain(`>${inactiveRoute.model}<`);
    expect(summary).toContain(">Inactive<");
    expect(markup).not.toContain("Team eligibility");
    expect(markup.match(/<button/g)).toHaveLength(1);
    expect(markup).toContain(`aria-label="Set as default (${route.routeId})"`);
  });

  it("only marks the exact selected generation and offers a newer active generation", async () => {
    respond(200, {
      routes: [route],
      defaultSettings: {
        ...defaultSettings,
        selection: {
          routeId: route.routeId,
          routeGeneration: "9007199254740992",
        },
      },
    });
    const client = queryClient();
    await client.query(options);
    const markup = render(client);
    const summary = markup.slice(
      markup.indexOf("<section"),
      markup.indexOf("</section>"),
    );
    expect(summary).toContain(`>${route.routeId}<`);
    expect(summary).toContain(">9007199254740992<");
    expect(summary).toContain(">Unavailable<");
    expect(markup).not.toContain("Team eligibility");
    expect(summary).not.toContain(route.routeGeneration);
    expect(summary).not.toContain(route.model);
    expect(markup.match(/<button/g)).toHaveLength(1);
  });

  it("keeps an unavailable default visible when the inventory is empty", async () => {
    respond(200, {
      routes: [],
      defaultSettings: {
        ...defaultSettings,
        selection: {
          routeId: route.routeId,
          routeGeneration: route.routeGeneration,
        },
      },
    });
    const client = queryClient();
    await client.query(options);
    const markup = render(client);
    expect(markup).toContain(`>${route.routeId}<`);
    expect(markup).toContain(`>${route.routeGeneration}<`);
    expect(markup).toContain(">Unavailable<");
    expect(markup).toContain("No inference routes are configured.");
    expect(markup).not.toContain("<button");
  });

  it("omits the action for the exact active default", async () => {
    respond(200, {
      routes: [route, inactiveRoute],
      defaultSettings: {
        ...defaultSettings,
        selection: {
          routeId: route.routeId,
          routeGeneration: route.routeGeneration,
        },
      },
    });
    const client = queryClient();
    await client.query(options);
    const markup = render(client);
    const summary = markup.slice(
      markup.indexOf("<section"),
      markup.indexOf("</section>"),
    );
    expect(summary).toContain(`>${route.model}<`);
    expect(summary).toContain(">Active<");
    expect(markup).toContain("Team eligibility");
    expect(markup).not.toContain("<button");
  });

  it("shows eligibility and actions from the current default revision", async () => {
    respond(200, {
      routes: [route],
      defaultSettings: {
        ...defaultSettings,
        selection: {
          routeId: route.routeId,
          routeGeneration: route.routeGeneration,
        },
      },
    });
    const client = queryClient();
    await client.query(options);
    client.setQueryData(
      [...defaultTeamsQueryKey, "older-revision", undefined],
      {
        defaultRevision: "older-revision",
        teams: [
          {
            groupId: "older",
            name: "Stale team",
            eligible: true,
            grantSequence: "2",
          },
        ],
      },
    );
    expect(render(client)).not.toContain("Stale team");

    client.setQueryData(
      [...defaultTeamsQueryKey, defaultSettings.revision, undefined],
      {
        defaultRevision: defaultSettings.revision,
        nextAfterGroupId: "opaque-cursor",
        teams: [
          {
            groupId: "eligible",
            name: "Eligible team",
            eligible: true,
            grantSequence: "3",
          },
          {
            groupId: "ineligible",
            name: "Ineligible team",
            eligible: false,
            grantSequence: "0",
          },
        ],
      },
    );
    const markup = render(client);
    expect(markup).toContain(">Eligible<");
    expect(markup).toContain(">Ineligible<");
    expect(markup).toContain(
      'aria-label="Revoke eligibility for Eligible team"',
    );
    expect(markup).toContain(
      'aria-label="Grant eligibility for Ineligible team"',
    );
    expect(markup).toContain(">Next page<");
  });

  it.each([false, true])(
    "sends the exact CAS and invalidates the team page after an action (currently eligible: %s)",
    async (eligible) => {
      const fetch = respond(200, {
        defaultRevision: defaultSettings.revision,
        grantSequence: "9007199254740994",
        eligible: !eligible,
      });
      const { client, action } = mountTeamAction(eligible);
      action();
      action();
      await vi.waitFor(() => expect(fetch).toHaveBeenCalledTimes(1));
      const [request] = fetch.mock.calls[0];
      expect(request.url).toBe(
        `https://api.example.test/api/v0/platform/inference/default-route/teams/${team.groupId}`,
      );
      expect(request.method).toBe("PUT");
      expect(request.cache).toBe("no-store");
      expect(await request.json()).toEqual({
        expectedRevision: defaultSettings.revision,
        expectedGrantSequence: team.grantSequence,
        eligible: !eligible,
      });
      await vi.waitFor(() =>
        expect(client.getQueryState(teamKey)?.isInvalidated).toBe(true),
      );
    },
  );

  it("blocks an already rendered action synchronously after the row, default, or session changes", () => {
    const fetch = respond(200, {});
    const { client, action } = mountTeamAction();
    client.setQueryData(teamKey, {
      ...teamPage,
      teams: [{ ...team, grantSequence: "0" }],
    });
    action();
    expect(client.isMutating()).toBe(0);

    client.setQueryData(teamKey, teamPage);
    client.setQueryData(options.queryKey, {
      ...selectedInventory,
      defaultSettings: {
        ...selectedInventory.defaultSettings,
        revision: "changed",
      },
    });
    action();
    expect(client.isMutating()).toBe(0);

    client.setQueryData(options.queryKey, selectedInventory);
    setAccessTokenProvider(undefined);
    action();
    expect(client.isMutating()).toBe(0);
    expect(fetch).not.toHaveBeenCalled();
  });

  it("clears the stale team page and refreshes the default inventory after a conflict", async () => {
    const fetch = respond(409, { title: "Conflict" });
    const { client, action } = mountTeamAction();
    action();
    await vi.waitFor(() => {
      expect(client.getQueryState(options.queryKey)?.isInvalidated).toBe(true);
      expect(client.getQueryData(teamKey)).toBeUndefined();
    });
    expect(fetch).toHaveBeenCalledTimes(1);
  });

  it("signals the page immediately when an eligibility change is denied", async () => {
    const fetch = respond(403, { title: "Private denial detail" });
    const onAccessDenied = vi.fn();
    const { action } = mountTeamAction(false, onAccessDenied);
    action();
    await vi.waitFor(() => expect(onAccessDenied).toHaveBeenCalledOnce());
    expect(fetch).toHaveBeenCalledTimes(1);
  });

  it("shows access denied and hides cached routes after a forbidden response", async () => {
    respond(403, { title: "Forbidden", detail: "Synthetic internal detail" });
    const client = queryClient();
    client.setQueryData(options.queryKey, {
      routes: [route],
      defaultSettings: {
        ...defaultSettings,
        selection: {
          routeId: route.routeId,
          routeGeneration: route.routeGeneration,
        },
      },
    });
    await expect(client.query(options)).rejects.toMatchObject({
      status: 403,
    });

    const markup = render(client);
    expect(markup).toContain('role="alert"');
    expect(markup).toContain(
      "Only platform administrators can view inference routes.",
    );
    expect(markup).not.toContain(route.routeId);
    expect(markup).not.toContain("Synthetic internal detail");
    expect(markup).not.toContain("Retry");
  });

  it("offers a retry after a service error", async () => {
    respond(503, { title: "Service Unavailable" });
    const client = queryClient();
    await expect(client.query(options)).rejects.toMatchObject({
      status: 503,
    });
    const markup = render(client);
    expect(markup).toContain(
      '<p role="alert">Unable to load inference routes.</p>',
    );
    expect(markup).toMatch(/<button[^>]*>Retry<\/button>/);
    expect(markup).not.toContain("No inference routes are configured.");
  });
});
