// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { QueryClient } from "@tanstack/react-query";
import { afterEach, describe, expect, it, vi } from "vitest";
import { apiSessionSignal, client } from "../api/client";
import {
  bindKeycloakSession,
  type AuthUser,
  type SessionKeycloak,
} from "./keycloakSession";

vi.mock("../env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

const bindings: Array<ReturnType<typeof bindKeycloakSession>> = [];
const keycloakFixture = (): SessionKeycloak => {
  const keycloak: SessionKeycloak = {
    authenticated: true,
    clientId: "trove-dashboard",
    isTokenExpired: vi.fn().mockReturnValue(false),
    token: "initial-token",
    tokenParsed: {
      iss: "https://identity.example.test/realms/trove",
      sub: "researcher-1",
      sid: "dashboard-login-1",
      aud: "trove-api",
      azp: "trove-dashboard",
      given_name: "Jane",
      family_name: "Researcher",
      email: "jane@example.test",
      realm_access: { roles: ["trove-researcher"] },
      groups: ["/Lab/admin", "/Lab/researcher"],
    },
    updateToken: vi
      .fn<SessionKeycloak["updateToken"]>()
      .mockResolvedValue(false),
    clearToken: () => {
      const hadToken = keycloak.token !== undefined;
      keycloak.authenticated = false;
      keycloak.token = undefined;
      keycloak.tokenParsed = undefined;
      if (hadToken) keycloak.onAuthLogout?.();
      return Promise.resolve();
    },
  };
  return keycloak;
};

const setup = (keycloak = keycloakFixture()) => {
  const cache = new QueryClient({
    defaultOptions: { queries: { retry: false } },
  });
  const onUser = vi.fn<(user: AuthUser | null) => void>();
  const onEnded = vi.fn<() => void>();
  const onExpired = vi.fn();
  const binding = bindKeycloakSession(keycloak, {
    onExpired,
    clearCache: () => cache.clear(),
    onUser,
    onEnded,
  });
  bindings.push(binding);
  const requests: Request[] = [];
  vi.stubGlobal("fetch", (input: RequestInfo | URL, init?: RequestInit) => {
    requests.push(new Request(input, init));
    return Promise.resolve(
      new Response(JSON.stringify({ value: "current" }), {
        headers: { "Content-Type": "application/json" },
      }),
    );
  });
  return { keycloak, cache, binding, onUser, onEnded, onExpired, requests };
};

afterEach(() => {
  for (const binding of bindings.splice(0).reverse()) binding.dispose();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

describe("Keycloak session lifetime", () => {
  it("clears platform inventory when the API realm role is removed on refresh", () => {
    const keycloak = keycloakFixture();
    keycloak.tokenParsed = {
      ...keycloak.tokenParsed,
      roles: ["platform-inference-fixture"],
      groups: [],
    };
    const { binding, cache, onUser, onEnded } = setup(keycloak);
    binding.synchronize();
    const inventory = ["listPlatformInferenceRoutes"];
    cache.setQueryData(inventory, { routes: [{ routeId: "private-route" }] });

    keycloak.token = "refreshed-token";
    keycloak.tokenParsed = { ...keycloak.tokenParsed, roles: [] };
    keycloak.onAuthRefreshSuccess?.();

    expect(onUser).toHaveBeenLastCalledWith(null);
    expect(onEnded).toHaveBeenCalledTimes(1);
    expect(cache.getQueryData(inventory)).toBeUndefined();
  });

  it("ends the session when refresh omits a previously empty API role claim", async () => {
    const keycloak = keycloakFixture();
    keycloak.tokenParsed = { ...keycloak.tokenParsed, roles: [], groups: [] };
    const { binding, cache, onUser, onEnded, requests } = setup(keycloak);
    binding.synchronize();
    cache.setQueryData(["private"], "old-data");

    keycloak.token = "refreshed-token";
    Reflect.deleteProperty(keycloak.tokenParsed, "roles");
    keycloak.onAuthRefreshSuccess?.();

    expect(onUser).toHaveBeenLastCalledWith(null);
    expect(onEnded).toHaveBeenCalledTimes(1);
    expect(cache.getQueryData(["private"])).toBeUndefined();
    await client.get({ url: "/fixture", throwOnError: true });
    expect(requests[0]?.headers.get("Authorization")).toBeNull();
  });

  it("allows signed-out initialization without ending or authenticating a session", async () => {
    const keycloak = keycloakFixture();
    await keycloak.clearToken();
    const { binding, onUser, onEnded } = setup(keycloak);
    keycloak.onAuthLogout?.();
    binding.synchronize();
    expect(onUser).toHaveBeenLastCalledWith(null);
    expect(onEnded).not.toHaveBeenCalled();
  });

  it("installs the token provider and publishes the initial user", async () => {
    const { keycloak, binding, onUser, onEnded, requests } = setup();
    binding.synchronize();
    await client.get({ url: "/fixture", throwOnError: true });
    expect(keycloak.updateToken).toHaveBeenCalledWith(30);
    expect(requests[0]?.headers.get("Authorization")).toBe(
      "Bearer initial-token",
    );
    expect(onUser).toHaveBeenLastCalledWith({
      name: "Jane Researcher",
      email: "jane@example.test",
      groupMemberships: { Lab: "admin" },
    });
    expect(onEnded).not.toHaveBeenCalled();
  });

  it("updates display claims on routine refresh without resetting requests or cached data", async () => {
    const { keycloak, binding, cache, onUser, onEnded, requests } = setup();
    binding.synchronize();
    cache.setQueryData(["private"], "existing");
    vi.mocked(keycloak.updateToken).mockImplementation(() => {
      keycloak.token = "refreshed-token";
      keycloak.tokenParsed = {
        ...keycloak.tokenParsed,
        given_name: "Updated",
        exp: 9999999999,
        groups: ["/Lab/researcher", "/Lab/admin", "/Lab/admin"],
      };
      keycloak.onAuthRefreshSuccess?.();
      return Promise.resolve(true);
    });
    await client.get({ url: "/fixture", throwOnError: true });
    expect(onUser).toHaveBeenLastCalledWith(
      expect.objectContaining({ name: "Updated Researcher" }),
    );
    expect(requests[0]?.headers.get("Authorization")).toBe(
      "Bearer refreshed-token",
    );
    expect(cache.getQueryData(["private"])).toBe("existing");
    expect(onEnded).not.toHaveBeenCalled();
  });

  it("aborts the old API lifetime before a refreshed token from another login can be sent", async () => {
    const { keycloak, binding, cache, onEnded, requests } = setup();
    binding.synchronize();
    const session = apiSessionSignal();
    cache.setQueryData(["private"], "old-data");
    vi.mocked(keycloak.updateToken).mockImplementation(() => {
      keycloak.token = "refreshed-token";
      keycloak.tokenParsed = {
        ...keycloak.tokenParsed,
        sid: "dashboard-login-2",
      };
      return Promise.resolve(true);
    });

    await expect(
      client.get({ url: "/fixture", throwOnError: true }),
    ).rejects.toMatchObject({ name: "AbortError" });
    expect(session.aborted).toBe(true);
    expect(cache.getQueryData(["private"])).toBeUndefined();
    expect(onEnded).toHaveBeenCalledOnce();
    expect(requests).toHaveLength(0);
  });

  it.each(["onAuthLogout", "onAuthError"] as const)(
    "%s closes requests, credentials and cached data together",
    async (event) => {
      const { keycloak, binding, cache, onUser, onEnded, requests } = setup();
      binding.synchronize();
      cache.setQueryData(["private"], "old-data");
      keycloak[event]?.();
      expect(keycloak.authenticated).toBe(false);
      expect(keycloak.token).toBeUndefined();
      expect(cache.getQueryData(["private"])).toBeUndefined();
      expect(onUser).toHaveBeenLastCalledWith(null);
      expect(onEnded).toHaveBeenCalledTimes(1);
      await client.get({ url: "/fixture", throwOnError: true });
      expect(requests[0]?.headers.get("Authorization")).toBeNull();
    },
  );

  it("ends once and detaches requests before Keycloak finishes clearing its token", async () => {
    const keycloak = keycloakFixture();
    const clearImmediately = keycloak.clearToken;
    let pendingClear: Promise<void> | undefined;
    keycloak.clearToken = () => {
      pendingClear = Promise.resolve().then(clearImmediately);
      return pendingClear;
    };
    const { binding, cache, onUser, onEnded, requests } = setup(keycloak);
    binding.synchronize();
    cache.setQueryData(["private"], "old-data");
    keycloak.onAuthLogout?.();
    expect(keycloak.token).toBe("initial-token");
    expect(cache.getQueryData(["private"])).toBeUndefined();
    expect(onUser).toHaveBeenLastCalledWith(null);
    await client.get({ url: "/fixture", throwOnError: true });
    expect(requests[0]?.headers.get("Authorization")).toBeNull();
    await pendingClear;
    expect(keycloak.token).toBeUndefined();
    expect(onEnded).toHaveBeenCalledTimes(1);
  });

  it("ends the session when Keycloak fails to clear its token", async () => {
    const keycloak = keycloakFixture();
    let attempts = 0;
    // A plain function: Vitest mocks observe returned promises, which would
    // mark an unhandled rejection as handled.
    keycloak.clearToken = () => {
      attempts += 1;
      return Promise.reject(new Error("Clear failed"));
    };
    const { binding, cache, onUser, onEnded, requests } = setup(keycloak);
    binding.synchronize();
    cache.setQueryData(["private"], "old-data");
    keycloak.onAuthLogout?.();
    // The token remains set after the failed clear, so a later event retries it.
    keycloak.onAuthLogout?.();
    expect(attempts).toBe(2);
    expect(cache.getQueryData(["private"])).toBeUndefined();
    expect(onUser).toHaveBeenLastCalledWith(null);
    expect(onEnded).toHaveBeenCalledTimes(1);
    await client.get({ url: "/fixture", throwOnError: true });
    expect(requests[0]?.headers.get("Authorization")).toBeNull();
    // Let Node report any unhandled clear rejection, which fails the Vitest run.
    await new Promise((resolve) => setTimeout(resolve, 0));
  });

  it.each([
    { sub: "other-researcher" },
    { iss: "https://other.example.test" },
    { aud: "other-api" },
    { azp: "trove-draft-client" },
    { groups: ["/Lab/researcher"] },
    { realm_access: { roles: [] } },
  ])("ends the session when authority changes: %j", (changes) => {
    const { keycloak, binding, cache, onEnded } = setup();
    binding.synchronize();
    cache.setQueryData(["private"], "old-data");
    keycloak.tokenParsed = { ...keycloak.tokenParsed, ...changes };
    keycloak.onAuthRefreshSuccess?.();
    expect(onEnded).toHaveBeenCalledTimes(1);
    expect(cache.getQueryData(["private"])).toBeUndefined();
    expect(keycloak.token).toBeUndefined();
  });

  it.each([
    { iss: "" },
    { sub: "" },
    { sid: undefined },
    { sid: "" },
    { sid: 42 },
    { sid: "é".repeat(128) },
    { aud: undefined },
    { aud: [] },
    { azp: undefined },
    { azp: "" },
    { azp: ["trove-dashboard"] },
    { groups: false },
    { groups: [null] },
    { realm_access: null },
    { roles: [null] },
  ])("rejects malformed authority claims at initialization: %j", (changes) => {
    const keycloak = keycloakFixture();
    // Model malformed decoded token data without asserting that it is a valid claim type.
    Object.assign(keycloak.tokenParsed ?? {}, changes);
    const { binding, onEnded } = setup(keycloak);
    binding.synchronize();
    expect(onEnded).toHaveBeenCalledTimes(1);
    expect(keycloak.token).toBeUndefined();
  });

  it("does not resurrect credentials when an old refresh finishes after logout", async () => {
    const { keycloak, binding, cache, onUser, onEnded } = setup();
    const oldClaims = keycloak.tokenParsed;
    let finish: () => void = vi.fn();
    let announce: () => void = vi.fn();
    const started = new Promise<void>((resolve) => {
      announce = resolve;
    });
    const refresh = new Promise<boolean>((resolve) => {
      finish = () => resolve(true);
    });
    vi.mocked(keycloak.updateToken).mockImplementation(() => {
      announce();
      return refresh;
    });
    binding.synchronize();
    const pending = client.get({ url: "/fixture", throwOnError: true });
    const rejected = expect(pending).rejects.toMatchObject({
      name: "AbortError",
    });
    await started;
    binding.end();
    await rejected;
    keycloak.authenticated = true;
    keycloak.token = "late-token";
    keycloak.tokenParsed = oldClaims;
    keycloak.onAuthRefreshSuccess?.();
    finish();
    await refresh;
    expect(keycloak.token).toBeUndefined();
    expect(keycloak.authenticated).toBe(false);
    expect(cache.getQueryCache().getAll()).toHaveLength(0);
    expect(onEnded).toHaveBeenCalledTimes(1);
    expect(onUser).toHaveBeenLastCalledWith(null);
  });

  it("ends immediately when refresh reports revoked credentials", async () => {
    const { keycloak, binding, onEnded, cache, requests } = setup();
    binding.synchronize();
    cache.setQueryData(["private"], "old-data");
    const revoked = Object.assign(new Error("Refresh rejected"), {
      response: new Response(null, { status: 400 }),
    });
    vi.mocked(keycloak.updateToken).mockImplementation(() => {
      keycloak.onAuthRefreshError?.();
      // The adapter's asynchronous clear can finish after updateToken rejects.
      return Promise.reject(revoked);
    });
    keycloak.onTokenExpired?.();
    await vi.waitFor(() => expect(onEnded).toHaveBeenCalledOnce());
    expect(keycloak.token).toBeUndefined();
    expect(cache.getQueryData(["private"])).toBeUndefined();
    expect(requests).toHaveLength(0);
  });

  it("does not adopt a different account through a new authentication callback", () => {
    const { keycloak, binding, cache, onEnded } = setup();
    binding.synchronize();
    cache.setQueryData(["private"], "old-data");
    keycloak.tokenParsed = { ...keycloak.tokenParsed, sub: "other-account" };
    keycloak.onAuthSuccess?.();
    expect(onEnded).toHaveBeenCalledTimes(1);
    expect(keycloak.authenticated).toBe(false);
    expect(cache.getQueryData(["private"])).toBeUndefined();
  });

  it("does not let an ignored network cancellation repopulate the cleared query cache", async () => {
    const { binding, cache } = setup();
    binding.synchronize();
    let announce: () => void = vi.fn();
    let finish: () => void = vi.fn();
    let respond: (response: Response) => void = vi.fn();
    const started = new Promise<void>((resolve) => {
      announce = resolve;
    });
    const completed = new Promise<void>((resolve) => {
      finish = resolve;
    });
    const response = new Promise<Response>((resolve) => {
      respond = resolve;
    });
    vi.stubGlobal("fetch", () => {
      announce();
      return response;
    });
    const pending = cache.query({
      queryKey: ["private"],
      queryFn: async () => {
        try {
          return await client.get({ url: "/fixture", throwOnError: true });
        } finally {
          finish();
        }
      },
    });
    const rejected = expect(pending).rejects.toBeDefined();
    await started;
    binding.end();
    await rejected;
    respond(
      new Response(JSON.stringify({ secret: "old-session" }), {
        headers: { "Content-Type": "application/json" },
      }),
    );
    await completed;
    expect(cache.getQueryData(["private"])).toBeUndefined();
    expect(cache.getQueryCache().getAll()).toHaveLength(0);
  });

  it("closes credentials and the UI even if cache cleanup fails", () => {
    const keycloak = keycloakFixture();
    let failCleanup = false;
    const failure = new Error("Cache cleanup failed");
    const onEnded = vi.fn();
    const binding = bindKeycloakSession(keycloak, {
      clearCache: () => {
        if (failCleanup) throw failure;
      },
      onUser: vi.fn(),
      onEnded,
      onExpired: vi.fn(),
    });
    bindings.push(binding);
    binding.synchronize();
    failCleanup = true;
    try {
      expect(() => binding.end()).toThrow(failure);
      expect(keycloak.token).toBeUndefined();
      expect(keycloak.authenticated).toBe(false);
      expect(onEnded).toHaveBeenCalledTimes(1);
    } finally {
      failCleanup = false;
    }
  });

  it("does not let old cleanup or initialization detach a replacement binding", async () => {
    const keycloak = keycloakFixture();
    const first = setup(keycloak);
    first.binding.synchronize();
    const current = setup(keycloak);
    current.binding.synchronize();
    current.cache.setQueryData(["private"], "current");
    first.binding.dispose();
    first.binding.synchronize();
    await client.get({ url: "/fixture", throwOnError: true });
    expect(current.requests[0]?.headers.get("Authorization")).toBe(
      "Bearer initial-token",
    );
    expect(current.cache.getQueryData(["private"])).toBe("current");
    keycloak.onAuthLogout?.();
    expect(current.onEnded).toHaveBeenCalledTimes(1);
  });
});

describe("Keycloak logout with browser exports", () => {
  const deferred = <T>() => {
    let resolve: (value: T | PromiseLike<T>) => void = () => {
      throw new Error("Promise resolver is not initialized");
    };
    const promise = new Promise<T>((accept) => {
      resolve = accept;
    });
    return { promise, resolve };
  };
  const logout = () =>
    vi.fn<() => Promise<void>>().mockResolvedValue(undefined);

  it("keeps the current session until the server confirms closure", async () => {
    const { binding, keycloak, onEnded } = setup();
    binding.synchronize();
    const inbound = deferred<Request>();
    const response = deferred<Response>();
    vi.stubGlobal("fetch", (request: Request) => {
      inbound.resolve(request);
      return response.promise;
    });
    const redirect = logout();
    const pending = binding.closeAndLogout(redirect);
    const request = await inbound.promise;
    expect(request.method).toBe("POST");
    expect(new URL(request.url).pathname).toBe(
      "/api/v0/exports/browser-downloads/close-session",
    );
    expect(request.headers.get("Authorization")).toBe("Bearer initial-token");
    expect(redirect).not.toHaveBeenCalled();
    expect(onEnded).not.toHaveBeenCalled();
    expect(keycloak.authenticated).toBe(true);
    response.resolve(new Response(null, { status: 204 }));
    await pending;
    expect(redirect).toHaveBeenCalledOnce();
    expect(onEnded).toHaveBeenCalledOnce();
    expect(keycloak.authenticated).toBe(false);
  });

  it("uses the current token and preserves sign-out retry after a transport failure", async () => {
    const { binding, keycloak, cache, onEnded } = setup();
    binding.synchronize();
    cache.setQueryData(["private"], "existing");
    vi.mocked(keycloak.updateToken).mockRejectedValue(
      new Error("Keycloak unavailable"),
    );
    const fetch = vi
      .fn<(request: Request) => Promise<Response>>()
      .mockRejectedValueOnce(new TypeError("Network unavailable"))
      .mockResolvedValueOnce(new Response(null, { status: 204 }));
    vi.stubGlobal("fetch", fetch);
    const redirect = logout();

    await expect(binding.closeAndLogout(redirect)).rejects.toThrow(
      "Network unavailable",
    );
    expect(keycloak.updateToken).not.toHaveBeenCalled();
    expect(redirect).not.toHaveBeenCalled();
    expect(onEnded).not.toHaveBeenCalled();
    expect(cache.getQueryData(["private"])).toBe("existing");
    expect(keycloak.token).toBe("initial-token");

    await binding.closeAndLogout(redirect);
    expect(
      fetch.mock.calls.map(([request]) => request.headers.get("Authorization")),
    ).toEqual(["Bearer initial-token", "Bearer initial-token"]);
    expect(keycloak.updateToken).not.toHaveBeenCalled();
    expect(redirect).toHaveBeenCalledOnce();
    expect(onEnded).toHaveBeenCalledOnce();
  });

  it.each(["api", "expiry timer"])(
    "allows sign-out retry when a pending %s refresh fails with a still-valid token",
    async (source) => {
      const { binding, keycloak, cache, onUser, onEnded } = setup();
      binding.synchronize();
      cache.setQueryData(["private"], "existing");
      const refreshStarted = deferred<undefined>();
      const refreshError = deferred<Error>();
      vi.mocked(keycloak.updateToken).mockImplementationOnce(async () => {
        refreshStarted.resolve(undefined);
        const error = await refreshError.promise;
        keycloak.onAuthRefreshError?.();
        throw error;
      });
      const closeStarted = deferred<Request>();
      const firstResponse = deferred<Response>();
      const fetch = vi
        .fn<(request: Request) => Promise<Response>>()
        .mockImplementationOnce((request) => {
          closeStarted.resolve(request);
          return firstResponse.promise;
        })
        .mockResolvedValueOnce(new Response(null, { status: 204 }));
      vi.stubGlobal("fetch", fetch);

      let apiRejection: Promise<unknown> | undefined;
      if (source === "api") {
        apiRejection = Promise.resolve(
          expect(
            client.get({ url: "/fixture", throwOnError: true }),
          ).rejects.toThrow("Keycloak temporarily unavailable"),
        );
      } else keycloak.onTokenExpired?.();
      await refreshStarted.promise;

      const redirect = logout();
      const firstAttempt = expect(
        binding.closeAndLogout(redirect),
      ).rejects.toMatchObject({
        status: 503,
      });
      const originalClose = await closeStarted.promise;
      expect(originalClose.headers.get("Authorization")).toBe(
        "Bearer initial-token",
      );
      refreshError.resolve(
        Object.assign(new Error("Keycloak temporarily unavailable"), {
          response: new Response(null, { status: 503 }),
        }),
      );
      firstResponse.resolve(new Response(null, { status: 503 }));
      await Promise.all([apiRejection, firstAttempt]);

      expect(originalClose.signal.aborted).toBe(false);
      expect(cache.getQueryData(["private"])).toBe("existing");
      expect(onUser).toHaveBeenLastCalledWith(
        expect.objectContaining({ name: "Jane Researcher" }),
      );
      expect(onEnded).not.toHaveBeenCalled();
      expect(keycloak.token).toBe("initial-token");
      expect(redirect).not.toHaveBeenCalled();

      vi.mocked(keycloak.isTokenExpired).mockReturnValue(true);
      vi.mocked(keycloak.updateToken).mockImplementationOnce(() => {
        keycloak.token = "refreshed-token";
        vi.mocked(keycloak.isTokenExpired).mockReturnValue(false);
        keycloak.onAuthRefreshSuccess?.();
        return Promise.resolve(true);
      });
      await binding.closeAndLogout(redirect);
      expect(
        fetch.mock.calls.map(([request]) =>
          request.headers.get("Authorization"),
        ),
      ).toEqual(["Bearer initial-token", "Bearer refreshed-token"]);
      expect(redirect).toHaveBeenCalledOnce();
      expect(onEnded).toHaveBeenCalledOnce();
    },
  );

  it("keeps the view and cached data while expiry renewal is pending and sends waiting requests with the renewed token", async () => {
    const { binding, keycloak, cache, onUser, onExpired, requests } = setup();
    binding.synchronize();
    const beforeExpiry = apiSessionSignal();
    cache.setQueryData(["private"], "old data");
    const held = deferred<boolean>();
    vi.mocked(keycloak.updateToken).mockReturnValueOnce(held.promise);
    vi.mocked(keycloak.isTokenExpired).mockReturnValue(true);

    keycloak.onTokenExpired?.();
    const read = client.get({ url: "/fixture", throwOnError: true });
    await vi.waitFor(() => expect(keycloak.updateToken).toHaveBeenCalledOnce());
    expect(beforeExpiry.aborted).toBe(false);
    expect(onExpired).not.toHaveBeenCalled();
    expect(onUser).toHaveBeenLastCalledWith(
      expect.objectContaining({ name: "Jane Researcher" }),
    );
    expect(cache.getQueryData(["private"])).toBe("old data");
    expect(requests).toHaveLength(0);

    keycloak.token = "fresh-same-session";
    vi.mocked(keycloak.isTokenExpired).mockReturnValue(false);
    keycloak.onAuthRefreshSuccess?.();
    held.resolve(true);
    await read;
    expect(requests).toHaveLength(1);
    expect(requests[0]?.headers.get("Authorization")).toBe(
      "Bearer fresh-same-session",
    );
    expect(keycloak.updateToken).toHaveBeenCalledOnce();
    expect(onExpired).not.toHaveBeenCalled();
    expect(cache.getQueryData(["private"])).toBe("old data");
    expect(beforeExpiry.aborted).toBe(false);
  });

  it.each(["first request", "concurrent request"])(
    "holds the %s for renewal after expiry and fails it closed when renewal fails",
    async (source) => {
      const { binding, keycloak, cache, onUser, onExpired, requests } = setup();
      binding.synchronize();
      const signal = apiSessionSignal();
      cache.setQueryData(["private"], "old data");
      const held = deferred<undefined>();
      const started = deferred<undefined>();
      vi.mocked(keycloak.updateToken).mockImplementationOnce(async () => {
        started.resolve(undefined);
        await held.promise;
        keycloak.onAuthRefreshError?.();
        throw Object.assign(new Error("Keycloak unavailable"), {
          response: new Response(null, { status: 503 }),
        });
      });
      const read = () =>
        expect(
          client.get({ url: "/fixture", throwOnError: true }),
        ).rejects.toMatchObject({ name: "AbortError" });
      const pending = [];
      if (source === "concurrent request") {
        pending.push(read());
        await started.promise;
      }
      vi.mocked(keycloak.isTokenExpired).mockReturnValue(true);
      pending.push(read());
      await started.promise;
      await new Promise((resolve) => setTimeout(resolve, 0));
      expect(signal.aborted).toBe(false);
      expect(onExpired).not.toHaveBeenCalled();
      expect(cache.getQueryData(["private"])).toBe("old data");

      held.resolve(undefined);
      await Promise.all(pending);
      expect(signal.aborted).toBe(true);
      expect(onExpired).toHaveBeenCalledOnce();
      expect(onUser).toHaveBeenLastCalledWith(null);
      expect(cache.getQueryCache().getAll()).toHaveLength(0);
      expect(requests).toHaveLength(0);
      expect(keycloak.updateToken).toHaveBeenCalledOnce();
    },
  );

  it("hides the view and fails waiting requests closed when renewal outlasts its bound", async () => {
    vi.useFakeTimers();
    try {
      const { binding, keycloak, cache, onUser, onExpired, requests } = setup();
      binding.synchronize();
      cache.setQueryData(["private"], "old data");
      const held = deferred<boolean>();
      vi.mocked(keycloak.updateToken).mockReturnValueOnce(held.promise);
      vi.mocked(keycloak.isTokenExpired).mockReturnValue(true);

      keycloak.onTokenExpired?.();
      const read = expect(
        client.get({ url: "/fixture", throwOnError: true }),
      ).rejects.toMatchObject({ name: "AbortError" });
      await vi.advanceTimersByTimeAsync(9_999);
      expect(onExpired).not.toHaveBeenCalled();
      expect(cache.getQueryData(["private"])).toBe("old data");
      await vi.advanceTimersByTimeAsync(1);
      await read;
      expect(onExpired).toHaveBeenCalledOnce();
      expect(onUser).toHaveBeenLastCalledWith(null);
      expect(cache.getQueryCache().getAll()).toHaveLength(0);
      expect(requests).toHaveLength(0);

      // A late same-session renewal reopens the view without the cleared data.
      keycloak.token = "fresh-same-session";
      vi.mocked(keycloak.isTokenExpired).mockReturnValue(false);
      keycloak.onAuthRefreshSuccess?.();
      held.resolve(true);
      await vi.advanceTimersByTimeAsync(0);
      expect(onUser).toHaveBeenLastCalledWith(
        expect.objectContaining({ name: "Jane Researcher" }),
      );
      expect(cache.getQueryCache().getAll()).toHaveLength(0);
      expect(vi.getTimerCount()).toBe(0);
      await client.get({ url: "/fixture", throwOnError: true });
      expect(requests[0]?.headers.get("Authorization")).toBe(
        "Bearer fresh-same-session",
      );
    } finally {
      vi.useRealTimers();
    }
  });

  it("clears the renewal bound after a timely renewal and arms a new one at the next expiry", async () => {
    vi.useFakeTimers();
    try {
      const { binding, keycloak, onExpired } = setup();
      binding.synchronize();
      vi.mocked(keycloak.isTokenExpired).mockReturnValue(true);
      vi.mocked(keycloak.updateToken).mockImplementationOnce(() => {
        keycloak.token = "fresh-same-session";
        vi.mocked(keycloak.isTokenExpired).mockReturnValue(false);
        keycloak.onAuthRefreshSuccess?.();
        return Promise.resolve(true);
      });
      keycloak.onTokenExpired?.();
      await vi.advanceTimersByTimeAsync(0);
      expect(keycloak.updateToken).toHaveBeenCalledOnce();
      expect(vi.getTimerCount()).toBe(0);

      const held = deferred<boolean>();
      vi.mocked(keycloak.updateToken).mockReturnValueOnce(held.promise);
      vi.mocked(keycloak.isTokenExpired).mockReturnValue(true);
      keycloak.onTokenExpired?.();
      await vi.advanceTimersByTimeAsync(9_999);
      expect(onExpired).not.toHaveBeenCalled();
      await vi.advanceTimersByTimeAsync(1);
      expect(onExpired).toHaveBeenCalledOnce();
      held.resolve(false);
      await vi.advanceTimersByTimeAsync(0);
    } finally {
      vi.useRealTimers();
    }
  });

  it("stops the renewal bound when the session ends during renewal", async () => {
    vi.useFakeTimers();
    try {
      const { binding, keycloak, onEnded, onExpired } = setup();
      binding.synchronize();
      // Keycloak throws once its credentials are cleared.
      vi.mocked(keycloak.isTokenExpired).mockImplementation(() => {
        if (!keycloak.tokenParsed) throw new Error("Not authenticated");
        return true;
      });
      vi.mocked(keycloak.updateToken).mockReturnValueOnce(
        deferred<boolean>().promise,
      );
      keycloak.onTokenExpired?.();
      await vi.advanceTimersByTimeAsync(0);
      expect(keycloak.updateToken).toHaveBeenCalledOnce();

      await keycloak.clearToken();
      expect(onEnded).toHaveBeenCalledOnce();
      expect(vi.getTimerCount()).toBe(0);
      await vi.advanceTimersByTimeAsync(10_000);
      expect(onExpired).not.toHaveBeenCalled();
    } finally {
      vi.useRealTimers();
    }
  });

  it("renews an expired token when a view binds after an unbound expiry", async () => {
    const first = setup();
    first.binding.synchronize();
    const { keycloak } = first;
    first.binding.dispose();
    const held = deferred<boolean>();
    vi.mocked(keycloak.updateToken).mockReturnValueOnce(held.promise);
    vi.mocked(keycloak.isTokenExpired).mockReturnValue(true);
    keycloak.onTokenExpired?.();
    expect(keycloak.updateToken).not.toHaveBeenCalled();

    const current = setup(keycloak);
    await vi.waitFor(() => expect(keycloak.updateToken).toHaveBeenCalledOnce());
    expect(current.onExpired).not.toHaveBeenCalled();
    expect(current.onUser).toHaveBeenLastCalledWith(
      expect.objectContaining({ name: "Jane Researcher" }),
    );
    keycloak.token = "fresh-same-session";
    vi.mocked(keycloak.isTokenExpired).mockReturnValue(false);
    keycloak.onAuthRefreshSuccess?.();
    held.resolve(true);
    await client.get({ url: "/fixture", throwOnError: true });
    expect(current.requests[0]?.headers.get("Authorization")).toBe(
      "Bearer fresh-same-session",
    );
    expect(current.onExpired).not.toHaveBeenCalled();
  });

  it("delivers the SDK's captured expiry callback to the rebound view", async () => {
    const first = setup();
    first.binding.synchronize();
    const { keycloak } = first;
    const captured = keycloak.onTokenExpired;
    first.binding.dispose();
    const current = setup(keycloak);
    current.binding.synchronize();
    current.cache.setQueryData(["private"], "current data");
    vi.mocked(keycloak.updateToken).mockRejectedValueOnce(
      Object.assign(new Error("Keycloak unavailable"), {
        response: new Response(null, { status: 503 }),
      }),
    );
    vi.mocked(keycloak.isTokenExpired).mockReturnValue(true);
    captured?.();
    expect(current.onExpired).not.toHaveBeenCalled();
    await vi.waitFor(() => expect(current.onExpired).toHaveBeenCalledOnce());
    expect(keycloak.updateToken).toHaveBeenCalledOnce();
    expect(current.onUser).toHaveBeenLastCalledWith(null);
    expect(current.cache.getQueryCache().getAll()).toHaveLength(0);
    expect(first.onExpired).not.toHaveBeenCalled();
  });

  it("keeps an authority change terminal across a rebind and a late SDK success", async () => {
    const first = setup();
    first.binding.synchronize();
    const { keycloak } = first;
    const original = keycloak.tokenParsed;
    const held = deferred<boolean>();
    vi.mocked(keycloak.updateToken).mockReturnValueOnce(held.promise);
    const read = expect(
      client.get({ url: "/fixture", throwOnError: true }),
    ).rejects.toMatchObject({ name: "AbortError" });
    await vi.waitFor(() => expect(keycloak.updateToken).toHaveBeenCalledOnce());
    first.binding.dispose();
    keycloak.tokenParsed = { ...original, sid: "other-login" };
    const current = setup(keycloak);
    current.binding.synchronize();
    expect(current.onEnded).toHaveBeenCalledOnce();

    // The SDK installs the response and invokes the current handler before
    // resolving the original updateToken call.
    keycloak.token = "late-original-token";
    keycloak.tokenParsed = original;
    keycloak.onAuthRefreshSuccess?.();
    held.resolve(true);
    await read;
    expect(current.onUser.mock.calls.every(([user]) => user === null)).toBe(
      true,
    );
    expect(current.onEnded).toHaveBeenCalledOnce();
    await client.get({ url: "/fixture", throwOnError: true });
    expect(current.requests[0]?.headers.has("Authorization")).toBe(false);
  });

  it.each(["success", "revocation"])(
    "keeps the replacement SDK active after late %s from the old SDK",
    async (outcome) => {
      const first = setup();
      first.binding.synchronize();
      const held = deferred<boolean>();
      const sdkUpdate = held.promise.then(async () => {
        if (outcome === "revocation") {
          await first.keycloak.clearToken();
          first.keycloak.onAuthRefreshError?.();
          throw Object.assign(new Error("Refresh revoked"), {
            response: new Response(null, { status: 400 }),
          });
        }
        first.keycloak.token = "late-original-token";
        first.keycloak.onAuthRefreshSuccess?.();
        return true;
      });
      vi.mocked(first.keycloak.updateToken).mockReturnValueOnce(sdkUpdate);
      const read = expect(
        client.get({ url: "/fixture", throwOnError: true }),
      ).rejects.toMatchObject({ name: "AbortError" });
      await vi.waitFor(() =>
        expect(first.keycloak.updateToken).toHaveBeenCalledOnce(),
      );
      const replacementSDK = keycloakFixture();
      replacementSDK.token = "replacement-token";
      replacementSDK.tokenParsed = {
        ...replacementSDK.tokenParsed,
        sid: "replacement-login",
      };
      const current = setup(replacementSDK);
      current.binding.synchronize();
      current.cache.setQueryData(["private"], "current data");
      const signal = apiSessionSignal();
      held.resolve(true);
      await sdkUpdate.catch(() => undefined);
      await read;
      await client.get({ url: "/fixture", throwOnError: true });
      expect(current.onEnded).not.toHaveBeenCalled();
      expect(current.onExpired).not.toHaveBeenCalled();
      expect(signal.aborted).toBe(false);
      expect(current.cache.getQueryData(["private"])).toBe("current data");
      expect(current.requests[0]?.headers.get("Authorization")).toBe(
        "Bearer replacement-token",
      );
    },
  );

  it("cancels a rebound view's sign-out wait without reopening access", async () => {
    vi.useFakeTimers();
    try {
      const first = setup();
      first.binding.synchronize();
      const { keycloak } = first;
      const held = deferred<boolean>();
      vi.mocked(keycloak.updateToken).mockReturnValueOnce(held.promise);
      vi.mocked(keycloak.isTokenExpired).mockReturnValue(true);
      const redirect = logout();
      const cancelled = expect(
        first.binding.closeAndLogout(redirect),
      ).rejects.toMatchObject({ name: "AbortError" });
      await vi.advanceTimersByTimeAsync(0);
      first.binding.dispose();
      const current = setup(keycloak);
      await cancelled;
      expect(vi.getTimerCount()).toBe(0);
      keycloak.token = "fresh-for-closure";
      vi.mocked(keycloak.isTokenExpired).mockReturnValue(false);
      keycloak.onAuthRefreshSuccess?.();
      held.resolve(true);
      await vi.advanceTimersByTimeAsync(0);
      expect(current.onExpired).toHaveBeenCalledOnce();
      expect(current.onUser).not.toHaveBeenCalled();
      expect(current.requests).toHaveLength(0);
      expect(redirect).not.toHaveBeenCalled();
    } finally {
      vi.useRealTimers();
    }
  });

  it.each(["expiry callback", "sign-out"])(
    "bounds sign-out when %s first observes expiry and fences only on explicit retry",
    async (source) => {
      vi.useFakeTimers();
      try {
        const { binding, keycloak, onUser, onExpired } = setup();
        binding.synchronize();
        const held = deferred<boolean>();
        vi.mocked(keycloak.updateToken).mockReturnValueOnce(held.promise);
        vi.mocked(keycloak.isTokenExpired).mockReturnValue(true);
        const fetch = vi
          .fn<(request: Request) => Promise<Response>>()
          .mockResolvedValueOnce(new Response(null, { status: 503 }))
          .mockResolvedValueOnce(new Response(null, { status: 204 }));
        vi.stubGlobal("fetch", fetch);

        if (source === "expiry callback") keycloak.onTokenExpired?.();
        const redirect = logout();
        const first = expect(
          binding.closeAndLogout(redirect),
        ).rejects.toMatchObject({
          name: "TimeoutError",
        });
        expect(onExpired).toHaveBeenCalledOnce();
        expect(onUser).toHaveBeenLastCalledWith(null);
        await vi.advanceTimersByTimeAsync(10_000);
        await first;
        expect(vi.getTimerCount()).toBe(0);
        expect(onExpired).toHaveBeenCalledOnce();
        expect(fetch).not.toHaveBeenCalled();
        expect(redirect).not.toHaveBeenCalled();
        expect(keycloak.updateToken).toHaveBeenCalledOnce();

        keycloak.token = "fresh-for-closure";
        vi.mocked(keycloak.isTokenExpired).mockReturnValue(false);
        keycloak.onAuthRefreshSuccess?.();
        held.resolve(true);
        await vi.advanceTimersByTimeAsync(1);
        expect(onUser).toHaveBeenLastCalledWith(null);
        expect(fetch).not.toHaveBeenCalled();

        await expect(binding.closeAndLogout(redirect)).rejects.toMatchObject({
          status: 503,
        });
        expect(redirect).not.toHaveBeenCalled();
        await binding.closeAndLogout(redirect);
        expect(fetch).toHaveBeenCalledTimes(2);
        expect(vi.getTimerCount()).toBe(0);
        for (const [request] of fetch.mock.calls) {
          expect(request.url).toMatch(/browser-downloads\/close-session$/);
          expect(request.headers.get("Authorization")).toBe(
            "Bearer fresh-for-closure",
          );
        }
        expect(redirect).toHaveBeenCalledOnce();
      } finally {
        vi.useRealTimers();
      }
    },
  );

  it("clears cached access when expiry renewal returns 503 and keeps only session closure available", async () => {
    const { binding, keycloak, cache, onUser, onExpired } = setup();
    binding.synchronize();
    cache.setQueryData(["private"], "existing");
    const protectedSession = apiSessionSignal();
    const oldRequest = deferred<Request>();
    const oldResponse = deferred<Response>();
    const fetch = vi
      .fn<(request: Request) => Promise<Response>>()
      .mockImplementationOnce((request) => {
        oldRequest.resolve(request);
        return oldResponse.promise;
      })
      .mockResolvedValueOnce(new Response(null, { status: 503 }))
      .mockResolvedValueOnce(new Response(null, { status: 204 }));
    vi.stubGlobal("fetch", fetch);
    const oldResult = expect(
      client.get({ url: "/fixture", throwOnError: true }),
    ).rejects.toMatchObject({ name: "AbortError" });
    const request = await oldRequest.promise;
    vi.mocked(keycloak.isTokenExpired).mockReturnValue(true);
    vi.mocked(keycloak.updateToken).mockImplementationOnce(() => {
      keycloak.onAuthRefreshError?.();
      return Promise.reject(
        Object.assign(new Error("Keycloak unavailable"), {
          response: new Response(null, { status: 503 }),
        }),
      );
    });

    keycloak.onTokenExpired?.();
    await vi.waitFor(() => expect(onExpired).toHaveBeenCalledOnce());
    expect(onUser).toHaveBeenLastCalledWith(null);
    expect(cache.getQueryData(["private"])).toBeUndefined();
    expect(protectedSession.aborted).toBe(true);
    expect(request.signal.aborted).toBe(true);
    oldResponse.resolve(Response.json({ private: "late" }));
    await oldResult;

    const redirect = logout();
    vi.mocked(keycloak.updateToken).mockImplementationOnce(() => {
      keycloak.token = "renewed-for-closure";
      vi.mocked(keycloak.isTokenExpired).mockReturnValue(false);
      keycloak.onAuthRefreshSuccess?.();
      return Promise.resolve(true);
    });
    await expect(
      client.get({ url: "/fixture", throwOnError: true }),
    ).rejects.toMatchObject({ name: "AbortError" });
    expect(fetch).toHaveBeenCalledOnce();
    await expect(binding.closeAndLogout(redirect)).rejects.toMatchObject({
      status: 503,
    });
    expect(onUser).toHaveBeenLastCalledWith(null);
    expect(cache.getQueryData(["private"])).toBeUndefined();
    expect(redirect).not.toHaveBeenCalled();
    await binding.closeAndLogout(redirect);
    expect(fetch).toHaveBeenCalledTimes(3);
    const close = fetch.mock.calls[1]?.[0];
    expect(new URL(close.url).pathname).toBe(
      "/api/v0/exports/browser-downloads/close-session",
    );
    expect(close.headers.get("Authorization")).toBe(
      "Bearer renewed-for-closure",
    );
    expect(onUser.mock.calls.slice(-2)).toEqual([[null], [null]]);
    expect(redirect).toHaveBeenCalledOnce();
  });

  it("reopens an expired session on request after a failed renewal", async () => {
    const { binding, keycloak, onUser, onExpired, requests } = setup();
    binding.synchronize();
    const unavailable = Object.assign(new Error("Keycloak unavailable"), {
      response: new Response(null, { status: 503 }),
    });
    vi.mocked(keycloak.isTokenExpired).mockReturnValue(true);
    vi.mocked(keycloak.updateToken).mockRejectedValueOnce(unavailable);
    keycloak.onTokenExpired?.();
    await vi.waitFor(() => expect(onExpired).toHaveBeenCalledOnce());

    vi.mocked(keycloak.updateToken).mockRejectedValueOnce(unavailable);
    await expect(binding.reconnect()).rejects.toBe(unavailable);
    expect(onUser).toHaveBeenLastCalledWith(null);

    vi.mocked(keycloak.updateToken).mockImplementationOnce(() => {
      keycloak.token = "renewed-on-request";
      vi.mocked(keycloak.isTokenExpired).mockReturnValue(false);
      keycloak.onAuthRefreshSuccess?.();
      return Promise.resolve(true);
    });
    await binding.reconnect();
    expect(onUser).toHaveBeenLastCalledWith(
      expect.objectContaining({ name: "Jane Researcher" }),
    );
    await client.get({ url: "/fixture", throwOnError: true });
    expect(requests[0]?.headers.get("Authorization")).toBe(
      "Bearer renewed-on-request",
    );
  });

  it("reports a reconnect whose renewed token still counts as expired", async () => {
    const { binding, keycloak, onUser, onExpired } = setup();
    binding.synchronize();
    vi.mocked(keycloak.isTokenExpired).mockReturnValue(true);
    vi.mocked(keycloak.updateToken)
      .mockRejectedValueOnce(new Error("offline"))
      .mockResolvedValueOnce(true);
    keycloak.onTokenExpired?.();
    await vi.waitFor(() => expect(onExpired).toHaveBeenCalledOnce());

    await expect(binding.reconnect()).rejects.toThrow("already expired");
    expect(onUser).toHaveBeenLastCalledWith(null);
  });

  it("bounds the wait for a reconnect and accepts a later renewal", async () => {
    vi.useFakeTimers();
    try {
      const { binding, keycloak, onUser, onExpired } = setup();
      binding.synchronize();
      const held = deferred<boolean>();
      vi.mocked(keycloak.isTokenExpired).mockReturnValue(true);
      vi.mocked(keycloak.updateToken)
        .mockRejectedValueOnce(new Error("offline"))
        .mockReturnValueOnce(held.promise);
      keycloak.onTokenExpired?.();
      await vi.advanceTimersByTimeAsync(0);
      expect(onExpired).toHaveBeenCalledOnce();

      const timedOut = expect(binding.reconnect()).rejects.toMatchObject({
        name: "TimeoutError",
      });
      await vi.advanceTimersByTimeAsync(10_000);
      await timedOut;
      expect(onUser).toHaveBeenLastCalledWith(null);

      keycloak.token = "fresh-same-session";
      vi.mocked(keycloak.isTokenExpired).mockReturnValue(false);
      held.resolve(true);
      await vi.advanceTimersByTimeAsync(0);
      expect(onUser).toHaveBeenLastCalledWith(
        expect.objectContaining({ name: "Jane Researcher" }),
      );
    } finally {
      vi.useRealTimers();
    }
  });

  it("does not send an expired token and can retry after the session refreshes", async () => {
    const { binding, keycloak, onEnded } = setup();
    binding.synchronize();
    vi.mocked(keycloak.isTokenExpired).mockReturnValue(true);
    const fetch = vi
      .fn<(request: Request) => Promise<Response>>()
      .mockResolvedValue(new Response(null, { status: 204 }));
    vi.stubGlobal("fetch", fetch);
    const redirect = logout();

    await expect(binding.closeAndLogout(redirect)).rejects.toMatchObject({
      status: 401,
    });
    expect(fetch).not.toHaveBeenCalled();
    expect(keycloak.updateToken).toHaveBeenCalledOnce();
    expect(onEnded).not.toHaveBeenCalled();

    vi.mocked(keycloak.updateToken).mockImplementationOnce(() => {
      keycloak.token = "refreshed-token";
      vi.mocked(keycloak.isTokenExpired).mockReturnValue(false);
      keycloak.onAuthRefreshSuccess?.();
      return Promise.resolve(true);
    });
    await binding.closeAndLogout(redirect);
    expect(fetch).toHaveBeenCalledOnce();
    expect(fetch.mock.calls[0]?.[0]?.headers.get("Authorization")).toBe(
      "Bearer refreshed-token",
    );
    expect(redirect).toHaveBeenCalledOnce();
  });

  it("allows a retry after a rejected or unexpected acknowledgement", async () => {
    const { binding, keycloak, onEnded } = setup();
    binding.synchronize();
    const fetch = vi
      .fn()
      .mockResolvedValueOnce(new Response(null, { status: 503 }))
      .mockResolvedValueOnce(Response.json({ state: "unconfirmed" }))
      .mockResolvedValueOnce(new Response(null, { status: 204 }));
    vi.stubGlobal("fetch", fetch);
    const redirect = logout();
    await expect(binding.closeAndLogout(redirect)).rejects.toThrow();
    await expect(binding.closeAndLogout(redirect)).rejects.toThrow();
    expect(redirect).not.toHaveBeenCalled();
    expect(onEnded).not.toHaveBeenCalled();
    expect(keycloak.authenticated).toBe(true);
    await binding.closeAndLogout(redirect);
    expect(redirect).toHaveBeenCalledOnce();
  });

  it("cannot send an old sign-out action under the replacement session", async () => {
    const first = setup();
    first.binding.synchronize();
    const replacement = setup();
    replacement.binding.synchronize();
    const redirect = logout();

    await expect(first.binding.closeAndLogout(redirect)).rejects.toMatchObject({
      name: "AbortError",
    });
    expect(replacement.requests).toHaveLength(0);
    expect(redirect).not.toHaveBeenCalled();
    expect(replacement.onEnded).not.toHaveBeenCalled();
  });

  it("does not redirect if the Keycloak session ID changes before acknowledgement", async () => {
    const { binding, keycloak, onEnded } = setup();
    binding.synchronize();
    const inbound = deferred<undefined>();
    const response = deferred<Response>();
    vi.stubGlobal("fetch", () => {
      inbound.resolve(undefined);
      return response.promise;
    });
    const redirect = logout();
    const pending = expect(
      binding.closeAndLogout(redirect),
    ).rejects.toMatchObject({
      name: "AbortError",
    });
    await inbound.promise;
    keycloak.token = "different-session-token";
    keycloak.tokenParsed = {
      ...keycloak.tokenParsed,
      sid: "other-login-session",
    };
    response.resolve(new Response(null, { status: 204 }));
    await pending;
    expect(redirect).not.toHaveBeenCalled();
    expect(onEnded).toHaveBeenCalledOnce();
    expect(keycloak.authenticated).toBe(true);
    expect(keycloak.token).toBe("different-session-token");
    keycloak.onAuthRefreshSuccess?.();
    expect(keycloak.token).toBe("different-session-token");
  });

  it("cannot log out a new browser session after an old close finishes", async () => {
    const { binding } = setup();
    binding.synchronize();
    const inbound = deferred<undefined>();
    const response = deferred<Response>();
    vi.stubGlobal("fetch", () => {
      inbound.resolve(undefined);
      return response.promise;
    });
    const redirect = logout();
    const pending = expect(binding.closeAndLogout(redirect)).rejects.toThrow();
    await inbound.promise;
    const replacement = setup();
    replacement.binding.synchronize();
    response.resolve(new Response(null, { status: 204 }));
    await pending;
    expect(redirect).not.toHaveBeenCalled();
    expect(replacement.keycloak.authenticated).toBe(true);
    expect(replacement.onEnded).not.toHaveBeenCalled();
  });
});
