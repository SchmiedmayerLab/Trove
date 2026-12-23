// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import {
  focusManager,
  QueryClient,
  QueryObserver,
} from "@tanstack/react-query";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { setAccessTokenProvider } from "./api/client";
import { groupListQueryOptions } from "./queries/group";
import {
  acceptanceMessage,
  acceptPendingTeamInvitations,
  teamInvitationAcceptanceReadOptions,
} from "./teamInvitationAcceptance";

vi.mock("./env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

const toast = vi.hoisted(() => ({ success: vi.fn(), error: vi.fn() }));
vi.mock("@schmiedmayerlab/grove-design-system", () => ({ toast }));

const acceptPath = "/api/v0/team-invitations/accept";
const groupsPath = "/api/v0/groups";
const team = {
  id: "8e4f3a52-62d2-4b4b-a3b6-2f1f1b0e5a01",
  name: "Example Lab",
  icon: "tree-pine",
  role: "researcher",
};

const serve = (accept: () => Response) => {
  const requested: string[] = [];
  vi.stubGlobal("fetch", (request: Request) => {
    const path = new URL(request.url).pathname;
    requested.push(`${request.method} ${path}`);
    if (path === acceptPath) return Promise.resolve(accept());
    if (path === groupsPath) return Promise.resolve(Response.json([team]));
    throw new Error(`Unexpected request to ${path}`);
  });
  return requested;
};

const accepted = (groupIds: string[]) =>
  Response.json({
    identityKind: "email",
    identity: "jane@example.com",
    accepted: groupIds.map((groupId) => ({
      invitationId: "1b8c4f0e-8a3c-4d55-9a0f-6c0a3f5e2d11",
      groupId,
      role: "researcher",
    })),
  });

let queryClient: QueryClient;
beforeEach(() => {
  setAccessTokenProvider(() => Promise.resolve("synthetic-access-token"));
  queryClient = new QueryClient();
  toast.success.mockClear();
  toast.error.mockClear();
});
afterEach(() => {
  setAccessTokenProvider(undefined);
  vi.unstubAllGlobals();
});

describe("accepting team invitations at sign-in", () => {
  it("accepts once per session and refreshes a team list that route guards hold", async () => {
    const requested = serve(() => accepted([team.id]));
    // A route guard read the list before; its static stale time ignores invalidation.
    queryClient.setQueryData(groupListQueryOptions().queryKey, []);
    await acceptPendingTeamInvitations(queryClient);
    await acceptPendingTeamInvitations(queryClient);
    expect(requested).toEqual([`POST ${acceptPath}`, `GET ${groupsPath}`]);
    expect(
      await queryClient.query({
        ...groupListQueryOptions(),
        staleTime: "static",
      }),
    ).toEqual([team]);
    expect(toast.success).toHaveBeenCalledOnce();
    expect(toast.success.mock.calls[0]?.[0]).toBe(
      "You joined Example Lab as a member.",
    );
  });

  it("shares one request between concurrent route loads", async () => {
    const requested = serve(() => accepted([]));
    await Promise.all([
      acceptPendingTeamInvitations(queryClient),
      acceptPendingTeamInvitations(queryClient),
    ]);
    expect(requested).toEqual([`POST ${acceptPath}`]);
    expect(toast.success).not.toHaveBeenCalled();
  });

  it("reports a failure without blocking the dashboard and checks again only on request", async () => {
    let fail = true;
    const requested = serve(() =>
      fail ?
        Response.json({ title: "Unavailable", status: 503 }, { status: 503 })
      : accepted([]),
    );
    await expect(acceptPendingTeamInvitations(queryClient)).resolves.toBe(
      undefined,
    );
    expect(toast.error).toHaveBeenCalledOnce();
    await acceptPendingTeamInvitations(queryClient);
    expect(requested).toHaveLength(1);
    fail = false;
    const result = await acceptPendingTeamInvitations(queryClient, {
      force: true,
    });
    expect(result?.identity).toBe("jane@example.com");
    expect(requested).toHaveLength(2);
  });
});

describe("reading the acceptance on a page", () => {
  it("sends no request after a failure, also on mount and focus", async () => {
    const requested = serve(() =>
      Response.json({ title: "Unavailable", status: 503 }, { status: 503 }),
    );
    await acceptPendingTeamInvitations(queryClient);
    const observer = new QueryObserver(
      queryClient,
      teamInvitationAcceptanceReadOptions(),
    );
    const unsubscribe = observer.subscribe(() => undefined);
    focusManager.setFocused(false);
    focusManager.setFocused(true);
    await Promise.resolve();
    unsubscribe();
    focusManager.setFocused();
    expect(requested).toEqual([`POST ${acceptPath}`]);
  });

  it("reports nothing when the session ends during the request", async () => {
    let release: (() => void) | undefined;
    vi.stubGlobal(
      "fetch",
      () =>
        new Promise<Response>((resolve) => {
          release = () => resolve(accepted([]));
        }),
    );
    const pending = acceptPendingTeamInvitations(queryClient);
    await vi.waitFor(() => expect(release).toBeDefined());
    queryClient.clear();
    await expect(pending).rejects.toThrow();
    release?.();
    expect(toast.error).not.toHaveBeenCalled();
  });
});

describe("the acceptance message", () => {
  it("names each joined team with the role in effect", () => {
    expect(
      acceptanceMessage(
        [
          { invitationId: "a", groupId: team.id, role: "researcher" },
          { invitationId: "b", groupId: "unknown", role: "admin" },
        ],
        [{ ...team, role: "researcher" }],
      ),
    ).toBe(
      "You joined Example Lab as a member and a team as an administrator.",
    );
  });
});
