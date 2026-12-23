// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { QueryClient, QueryObserver } from "@tanstack/react-query";
import {
  createMemoryHistory,
  createRootRoute,
  createRouter,
} from "@tanstack/react-router";
import { afterEach, describe, expect, it, vi } from "vitest";
import { setAccessTokenProvider } from "@/lib/api/client";
import type { PlatformInferenceRoutes } from "@/lib/api/generated/types.gen";
import { groupListQueryOptions } from "@/lib/queries/group";
import { studyListQueryOptions } from "@/lib/queries/study";
import { queryClient as appQueryClient } from "@/lib/queryClient";
import { Route } from "./~index";

vi.mock("@/lib/env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

const groupsPath = "/api/v0/groups";
const studiesPath = "/api/v0/groups/research-group/studies";
const platformPath = "/api/v0/platform/inference/routes";
const group = { id: "research-group", name: "Research group", icon: "study" };
const study = { id: "first-study", title: "First study" };
const inventory = {
  routes: [],
  defaultSettings: { revision: "c4997b39-7d38-4096-8377-958525af029c" },
} satisfies PlatformInferenceRoutes;

const loadDashboard = (
  replies: Partial<Record<string, { status: number; body: unknown }>>,
  beforeReply?: (request: Request) => Promise<void> | undefined,
) => {
  const requested: string[] = [];
  vi.stubGlobal("fetch", async (request: Request) => {
    const path = new URL(request.url).pathname;
    requested.push(path);
    const reply = replies[path];
    if (!reply) throw new Error(`Unexpected request to ${path}`);
    await beforeReply?.(request);
    return Response.json(reply.body, { status: reply.status });
  });
  setAccessTokenProvider(() => Promise.resolve("synthetic-access-token"));
  const defaults = appQueryClient.getDefaultOptions();
  const queryClient = new QueryClient({
    defaultOptions: {
      ...defaults,
      queries: { ...defaults.queries, retryDelay: 0 },
    },
  });
  const router = createRouter({
    routeTree: createRootRoute(),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });

  const context = {
    abortController: new AbortController(),
    buildLocation: router.buildLocation,
    cause: "enter" as const,
    context: { queryClient },
    location: router.state.location,
    matches: [],
    navigate: router.navigate,
    params: {},
    preload: false,
    routeId: "/(dashboard)/" as const,
    search: {},
  };

  return {
    abortController: context.abortController,
    load: Promise.resolve<unknown>(Route.options.beforeLoad?.(context)),
    queryClient,
    requested,
  };
};

afterEach(() => {
  setAccessTokenProvider(undefined);
  vi.unstubAllGlobals();
});

describe("Dashboard entry", () => {
  it("redirects a platform-only account after the server authorizes inventory access", async () => {
    const { load, requested } = loadDashboard({
      [groupsPath]: { status: 403, body: { title: "Groups forbidden" } },
      [platformPath]: { status: 200, body: inventory },
    });
    await expect(load).rejects.toMatchObject({
      options: { to: "/platform/inference" },
    });
    expect(requested).toEqual([groupsPath, platformPath]);
  });

  it.each(["navigation", "API session"])(
    "cancels the platform redirect when the %s ends during inventory",
    async (scope) => {
      const beforePlatformReply = vi.fn(
        (request: Request) =>
          new Promise<void>((resolve) => {
            request.signal.addEventListener("abort", () => resolve(), {
              once: true,
            });
          }),
      );
      const { abortController, load } = loadDashboard(
        {
          [groupsPath]: { status: 403, body: { title: "Groups forbidden" } },
          [platformPath]: { status: 200, body: inventory },
        },
        (request) =>
          new URL(request.url).pathname === platformPath ?
            beforePlatformReply(request)
          : undefined,
      );
      const cancelled = expect(load).rejects.toMatchObject({
        name: "AbortError",
      });
      await vi.waitFor(() =>
        expect(beforePlatformReply).toHaveBeenCalledOnce(),
      );
      const request = beforePlatformReply.mock.calls[0]?.[0];
      if (scope === "navigation") abortController.abort();
      else setAccessTokenProvider(undefined);
      expect(request.signal.aborted).toBe(true);
      await cancelled;
    },
  );

  it.each([groupsPath, studiesPath])(
    "stops waiting for %s while another observer keeps the fetch",
    async (heldPath) => {
      let allowReply: () => void = () => undefined;
      let start: (request: Request) => void = vi.fn();
      const reply = new Promise<void>((resolve) => {
        allowReply = resolve;
      });
      const started = new Promise<Request>((resolve) => {
        start = resolve;
      });
      const { abortController, load, queryClient, requested } = loadDashboard(
        {
          [groupsPath]: { status: 200, body: [group] },
          [studiesPath]: { status: 200, body: [study] },
        },
        (request) => {
          if (new URL(request.url).pathname !== heldPath) return;
          start(request);
          return reply;
        },
      );
      const cancelled = expect(load).rejects.toMatchObject({
        name: "AbortError",
      });
      const request = await started;
      const options =
        heldPath === groupsPath ?
          groupListQueryOptions()
        : studyListQueryOptions({ groupId: group.id });
      const observer = new QueryObserver(queryClient, {
        queryKey: options.queryKey,
      });
      const unsubscribe = observer.subscribe(() => undefined);
      try {
        abortController.abort();
        await cancelled;
        expect(request.signal.aborted).toBe(false);

        allowReply();
        await vi.waitFor(() =>
          expect(observer.getCurrentResult().data).toEqual(
            heldPath === groupsPath ? [group] : [study],
          ),
        );
        expect(requested).toEqual(
          heldPath === groupsPath ? [groupsPath] : [groupsPath, studiesPath],
        );
      } finally {
        allowReply();
        unsubscribe();
      }
    },
  );

  it("preserves the group denial when the platform inventory is forbidden too", async () => {
    const { load, requested } = loadDashboard({
      [groupsPath]: { status: 403, body: { title: "Groups forbidden" } },
      [platformPath]: { status: 403, body: { title: "Platform forbidden" } },
    });
    await expect(load).rejects.toMatchObject({
      status: 403,
      message: "Groups forbidden",
    });
    expect(requested).toEqual([groupsPath, platformPath]);
  });

  it.each([401, 503])(
    "propagates a group list %i without checking the platform",
    async (status) => {
      const { load, requested } = loadDashboard({
        [groupsPath]: { status, body: { title: "Group request failed" } },
      });
      await expect(load).rejects.toMatchObject({ status });
      expect(requested).toEqual(Array(status === 503 ? 4 : 1).fill(groupsPath));
    },
  );

  it("propagates a failed platform check instead of redirecting", async () => {
    const { load, requested } = loadDashboard({
      [groupsPath]: { status: 403, body: { title: "Groups forbidden" } },
      [platformPath]: { status: 503, body: { title: "Platform unavailable" } },
    });
    await expect(load).rejects.toMatchObject({ status: 503 });
    expect(requested).toEqual([groupsPath, platformPath]);
  });

  it("keeps onboarding for an empty group list without platform access", async () => {
    const { load, requested } = loadDashboard({
      [groupsPath]: { status: 200, body: [] },
      [platformPath]: { status: 403, body: { title: "Platform forbidden" } },
    });
    await expect(load).rejects.toMatchObject({
      options: { to: "/onboarding" },
    });
    expect(requested).toEqual([groupsPath, platformPath]);
  });

  it("redirects a platform administrator without a group to inference", async () => {
    const { load, requested } = loadDashboard({
      [groupsPath]: { status: 200, body: [] },
      [platformPath]: { status: 200, body: inventory },
    });
    await expect(load).rejects.toMatchObject({
      options: { to: "/platform/inference" },
    });
    expect(requested).toEqual([groupsPath, platformPath]);
  });

  it("propagates a failed platform check for an empty group list", async () => {
    const { load, requested } = loadDashboard({
      [groupsPath]: { status: 200, body: [] },
      [platformPath]: { status: 503, body: { title: "Platform unavailable" } },
    });
    await expect(load).rejects.toMatchObject({ status: 503 });
    expect(requested).toEqual([groupsPath, platformPath]);
  });

  it.each([
    { studies: [], to: "/$group", params: { group: group.id } },
    {
      studies: [study],
      to: "/$group/$study",
      params: { group: group.id, study: study.id },
    },
  ])(
    "keeps the researcher redirect to $to",
    async ({ studies, to, params }) => {
      const { load, requested } = loadDashboard({
        [groupsPath]: { status: 200, body: [group] },
        [studiesPath]: { status: 200, body: studies },
      });
      await expect(load).rejects.toMatchObject({ options: { to, params } });
      expect(requested).toEqual([groupsPath, studiesPath]);
    },
  );

  it.each([401, 403, 503])(
    "propagates a study-list %i without checking the platform",
    async (status) => {
      const { load, requested } = loadDashboard({
        [groupsPath]: { status: 200, body: [group] },
        [studiesPath]: { status, body: { title: "Study request failed" } },
      });
      await expect(load).rejects.toMatchObject({ status });
      expect(requested).toEqual([
        groupsPath,
        ...Array<string>(status === 503 ? 4 : 1).fill(studiesPath),
      ]);
    },
  );
});
