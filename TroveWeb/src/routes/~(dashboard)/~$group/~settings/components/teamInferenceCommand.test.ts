// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { afterEach, describe, expect, it, vi } from "vitest";
import {
  bindCredentialRetry,
  establishTeamInferenceConnection,
  isAccessDenied,
  prepareTeamInferenceConnection,
  readTeamInferenceRoutes,
  readTeamInferenceSelection,
  sameTeamRouteEvidence,
  teamInferenceRotationRetries,
  teamKeyReceiptMessage,
  writeTeamInferenceKey,
  writeTeamInferenceSelection,
} from "./teamInferenceCommand";

vi.mock("@/lib/env", () => ({
  env: { VITE_API_BASE_PATH: "https://team.example.test" },
}));

const id = (number: number) =>
  `41fb8aea-302b-4657-9cb2-${number.toString(16).padStart(12, "0")}`;
const group = id(1);
const connectionId = id(2);
const epoch = id(3);
const route = {
  routeId: "fixture",
  routeGeneration: "4",
  evidenceSHA256: "a".repeat(64),
  model: "Fixture",
};
const connection = {
  connectionId,
  ...route,
  status: "inactive",
  label: "Fixture connection",
};
const pinned = { id: id(5), label: "Assigned key", versionId: id(6) };
const active = { ...pinned, versionId: id(7) };
const signal = () => new AbortController().signal;
const metadata = { id: group, name: "Lab", icon: "test" };
const listen = (...responses: Response[]) => {
  const fetch = vi.fn<(request: Request) => Promise<Response>>();
  for (const response of responses) fetch.mockResolvedValueOnce(response);
  vi.stubGlobal("fetch", fetch);
  return fetch;
};
const json = Response.json.bind(Response);
const read = () =>
  readTeamInferenceSelection(group, connectionId, route, signal());

afterEach(() => vi.unstubAllGlobals());

describe("credentialless team connection setup", () => {
  const observed = {
    ...route,
    defaultGrant: {
      groupId: group,
      defaultRevision: id(4),
      grantSequence: "2",
    },
  };
  const prepare = () => {
    const attempt = prepareTeamInferenceConnection(observed, connection.label);
    if (!attempt) throw new Error("Fixture setup is invalid");
    return attempt;
  };

  it("replays the same UUID and exact credentialless body after an ambiguous failure", async () => {
    const attempt = prepare();
    const receipt = {
      ...connection,
      connectionId: attempt.connectionId.toUpperCase(),
    };
    const fetch = listen(
      json({ detail: "suppressed detail" }, { status: 503 }),
      json(receipt, { status: 201 }),
    );
    await expect(
      establishTeamInferenceConnection(group, attempt, signal()),
    ).rejects.toMatchObject({ status: 503, detail: undefined });
    await expect(
      establishTeamInferenceConnection(group, attempt, signal()),
    ).resolves.toBeUndefined();
    const requests = fetch.mock.calls.map(([request]) => request);
    expect(requests).toHaveLength(2);
    for (const request of requests) {
      expect(request).toMatchObject({ method: "PUT", cache: "no-store" });
      const url = new URL(request.url);
      expect(url.pathname).toBe(
        `/api/v0/groups/${group}/inference-connections/${attempt.connectionId}`,
      );
      expect(url.search).toBe("");
      expect(request.headers.has("Idempotency-Key")).toBe(false);
      expect(await request.json()).toEqual({
        routeId: observed.routeId,
        routeGeneration: observed.routeGeneration,
        evidenceSHA256: observed.evidenceSHA256,
        label: connection.label,
        defaultGrant: observed.defaultGrant,
      });
    }
  });

  it("omits an absent grant and checks the trimmed label's UTF-8 byte length", () => {
    expect(
      prepareTeamInferenceConnection(route, "  \u200BBilingual\u0085  ")?.body,
    ).toEqual({
      routeId: route.routeId,
      routeGeneration: route.routeGeneration,
      evidenceSHA256: route.evidenceSHA256,
      label: "Bilingual",
    });
    expect(prepareTeamInferenceConnection(route, "é".repeat(60))).toBeDefined();
    expect(
      prepareTeamInferenceConnection(route, "é".repeat(61)),
    ).toBeUndefined();
    expect(prepareTeamInferenceConnection(route, " \n  ")).toBeUndefined();
  });

  it("treats a changed default grant as changed evidence even on the same route revision", () => {
    expect(sameTeamRouteEvidence(prepare().body, observed)).toBe(true);
    expect(sameTeamRouteEvidence(prepare().body, route)).toBe(false);
    expect(
      sameTeamRouteEvidence(prepare().body, {
        ...observed,
        defaultGrant: { ...observed.defaultGrant, grantSequence: "3" },
      }),
    ).toBe(false);
  });

  it.each([
    { connectionId: id(99) },
    { status: "active" },
    { label: "Different label" },
    { label: "Fixture connection " },
    { routeGeneration: "5" },
    { evidenceSHA256: "b".repeat(64) },
    { credentialVersion: id(99) },
  ])(
    "withholds the credential flow on an inconsistent receipt %j",
    async (change) => {
      const attempt = prepare();
      listen(
        json(
          { ...connection, connectionId: attempt.connectionId, ...change },
          { status: 201 },
        ),
      );
      await expect(
        establishTeamInferenceConnection(group, attempt, signal()),
      ).rejects.toThrow("Invalid inference connection receipt");
    },
  );

  it("checks the server-normalized receipt label without changing the sent body", async () => {
    const attempt = prepare();
    attempt.body.label = "\u200BFixture connection\u0085";
    const fetch = listen(
      json(
        { ...connection, connectionId: attempt.connectionId },
        { status: 201 },
      ),
    );
    await expect(
      establishTeamInferenceConnection(group, attempt, signal()),
    ).resolves.toBeUndefined();
    expect(await fetch.mock.calls[0]?.[0].json()).toEqual(attempt.body);
  });

  it("sends nothing after the team's session is aborted", async () => {
    const fetch = listen();
    await expect(
      establishTeamInferenceConnection(group, prepare(), AbortSignal.abort()),
    ).rejects.toThrow();
    expect(fetch).not.toHaveBeenCalled();
  });
});

describe("team route and credential contract", () => {
  it("does not use another team's admin role or a platform role to authorize the route inventory", async () => {
    const fetch = listen(json(metadata), json(metadata), json(metadata));
    await expect(
      readTeamInferenceRoutes(
        group,
        { Lab: "researcher", Other: "admin" },
        signal(),
      ),
    ).resolves.toBeNull();
    await expect(
      readTeamInferenceRoutes(group, {}, signal()),
    ).resolves.toBeNull();
    await expect(
      readTeamInferenceRoutes(id(99), { Lab: "admin" }, signal()),
    ).resolves.toBeNull();
    expect(
      fetch.mock.calls.map(([request]) => new URL(request.url).pathname),
    ).toEqual([
      `/api/v0/groups/${group}`,
      `/api/v0/groups/${group}`,
      `/api/v0/groups/${id(99)}`,
    ]);
  });

  it("returns only the exact team's authorized route inventory", async () => {
    const eligible = {
      ...route,
      defaultGrant: {
        groupId: group,
        defaultRevision: id(4),
        grantSequence: "2",
      },
    };
    const fetch = listen(json(metadata), json([eligible]));
    await expect(
      readTeamInferenceRoutes(group, { Lab: "admin" }, signal()),
    ).resolves.toEqual({ teamName: "Lab", routes: [eligible] });
    expect(fetch.mock.calls[1]?.[0]).toMatchObject({
      cache: "no-store",
      method: "GET",
    });
    expect(fetch.mock.calls[1]?.[0].url).toContain(
      `/groups/${group}/inference-routes`,
    );
  });

  it("discards inventory with a default grant belonging to a different team", async () => {
    listen(
      json(metadata),
      json([
        {
          ...route,
          defaultGrant: {
            groupId: id(99),
            defaultRevision: id(4),
            grantSequence: "2",
          },
        },
      ]),
    );
    await expect(
      readTeamInferenceRoutes(group, { Lab: "admin" }, signal()),
    ).resolves.toEqual({ teamName: "Lab", routes: null });
  });

  it.each([403, 503])(
    "keeps verified team metadata after inventory returns %i",
    async (status) => {
      listen(json(metadata), json({}, { status }));
      await expect(
        readTeamInferenceRoutes(group, { Lab: "admin" }, signal()),
      ).resolves.toEqual({ teamName: "Lab", routes: null });
    },
  );

  it("propagates denial of team metadata before reading inventory", async () => {
    const fetch = listen(json({}, { status: 403 }));
    await expect(
      readTeamInferenceRoutes(group, { Lab: "admin" }, signal()),
    ).rejects.toMatchObject({ status: 403 });
    expect(fetch).toHaveBeenCalledTimes(1);
  });

  it.each([
    [{ routeGeneration: "5" }, "route-changed"],
    [{ evidenceSHA256: "b".repeat(64) }, "route-changed"],
    [{ routeId: "other" }, "route-changed"],
    [{ status: "disabled" }, "disabled"],
  ])("withholds credentials for %j metadata", async (change, availability) => {
    const fetch = listen(json({ ...connection, ...change }));
    await expect(read()).resolves.toEqual({
      label: connection.label,
      availability,
    });
    expect(fetch).toHaveBeenCalledTimes(1);
  });

  it("reads the exact connection metadata without a current route", async () => {
    const fetch = listen(json(connection));
    await expect(
      readTeamInferenceSelection(group, connectionId, undefined, signal()),
    ).resolves.toEqual({
      label: connection.label,
      availability: "route-unavailable",
    });
    expect(fetch).toHaveBeenCalledTimes(1);
    expect(new URL(fetch.mock.calls[0][0].url).pathname).toBe(
      `/api/v0/groups/${group}/inference-connections/${connectionId}`,
    );
  });

  it.each([403, 503])(
    "keeps verified metadata after selection returns %i",
    async (status) => {
      const fetch = listen(json(connection), json({}, { status }));
      await expect(read()).resolves.toEqual({
        label: connection.label,
        availability: "choices-unavailable",
      });
      expect(fetch).toHaveBeenCalledTimes(2);
    },
  );

  it("propagates denial of connection metadata before reading choices", async () => {
    const fetch = listen(json({}, { status: 403 }));
    await expect(read()).rejects.toMatchObject({ status: 403 });
    expect(fetch).toHaveBeenCalledTimes(1);
  });

  it("withholds actions when the server omits the custody capability", async () => {
    listen(json(connection), json({ choices: [active] }));
    await expect(read()).resolves.toMatchObject({
      availability: "choices-unavailable",
    });
  });

  it("keeps pinned and active assignment versions separate from team key status", async () => {
    const fetch = listen(
      json({ ...connection, credentialVersion: pinned.versionId }),
      json({
        supportsTeamOwnedCredential: false,
        credentialSelectionId: epoch,
        selectedAssignment: pinned,
        choices: [active],
      }),
    );
    await expect(read()).resolves.toEqual({
      availability: "eligible",
      label: connection.label,
      epoch,
      supportsTeamOwnedCredential: false,
      selected: pinned,
      choices: [active],
      teamKeyVersion: undefined,
    });
    expect(fetch.mock.calls[1]?.[0].url).toContain(
      `/groups/${group}/inference-connections/${connectionId}/credential-selection?limit=100`,
    );
  });

  it("recognizes an installed team key alongside active assignments", async () => {
    const installed = {
      ...connection,
      credentialVersion: id(9),
      last4: "test",
    };
    const selection = {
      supportsTeamOwnedCredential: true,
      credentialSelectionId: epoch,
      choices: [active],
    };
    listen(json(installed), json(selection), json(installed), json(selection));
    await expect(read()).resolves.toEqual({
      availability: "eligible",
      label: connection.label,
      epoch,
      selected: undefined,
      choices: [active],
      supportsTeamOwnedCredential: true,
      teamKeyVersion: id(9),
    });
  });

  it("discards a platform version read before its selected grant was revoked", async () => {
    const selection = {
      supportsTeamOwnedCredential: true,
      credentialSelectionId: epoch,
      choices: [active],
    };
    listen(
      json({ ...connection, credentialVersion: pinned.versionId }),
      json(selection),
      json(connection),
      json(selection),
    );
    await expect(read()).resolves.toMatchObject({
      availability: "eligible",
      selected: undefined,
      teamKeyVersion: undefined,
    });
  });

  it("withholds choices if the credential epoch changes while confirming key status", async () => {
    const installed = { ...connection, credentialVersion: id(9) };
    listen(
      json(installed),
      json({
        supportsTeamOwnedCredential: true,
        credentialSelectionId: epoch,
        choices: [active],
      }),
      json(installed),
      json({
        supportsTeamOwnedCredential: true,
        credentialSelectionId: id(22),
        choices: [active],
      }),
    );
    await expect(read()).resolves.toEqual({
      label: connection.label,
      availability: "choices-unavailable",
    });
  });

  it.each([false, true])(
    "pages choices and detects a changed epoch (%s)",
    async (changed) => {
      const first = Array.from({ length: 100 }, (_, index) => ({
        ...active,
        id: id(100 + index),
      }));
      const next = { ...active, id: id(200) };
      const fetch = listen(
        json(connection),
        json({
          supportsTeamOwnedCredential: true,
          credentialSelectionId: epoch,
          choices: first,
        }),
        json({
          supportsTeamOwnedCredential: true,
          credentialSelectionId: changed ? id(22) : epoch,
          choices: [next],
        }),
      );
      if (changed)
        await expect(read()).resolves.toEqual({
          label: connection.label,
          availability: "choices-unavailable",
        });
      else
        await expect(read()).resolves.toMatchObject({
          choices: [...first, next],
        });
      expect(
        new URL(fetch.mock.calls[2][0].url).searchParams.get("afterId"),
      ).toBe(id(199));
    },
  );

  it.each([
    [
      epoch,
      active,
      {
        expectedSelectionId: epoch,
        platformAssignmentId: active.id,
        platformVersionId: active.versionId,
      },
    ],
    [epoch, undefined, { expectedSelectionId: epoch }],
    [
      undefined,
      active,
      { platformAssignmentId: active.id, platformVersionId: active.versionId },
    ],
    [undefined, undefined, {}],
  ])(
    "sends only the applicable CAS and assignment fields",
    async (expectedEpoch, assignment, body) => {
      const fetch = listen(json({ credentialSelectionId: id(55) }));
      await expect(
        writeTeamInferenceSelection(
          group,
          connectionId,
          expectedEpoch,
          assignment,
          signal(),
        ),
      ).resolves.toBe(id(55));
      const req = fetch.mock.calls[0][0];
      expect(req.method).toBe("PUT");
      expect(await req.json()).toEqual(body);
    },
  );

  it("reports access denial without reading provider metadata from the failure body", async () => {
    listen(json({ detail: "hidden-provider-metadata" }, { status: 403 }));
    const pending = writeTeamInferenceKey(
      group,
      connectionId,
      "synthetic-key",
      id(30),
      signal(),
    );
    await expect(pending).rejects.toMatchObject({
      status: 403,
      detail: undefined,
    });
    await expect(pending.catch(isAccessDenied)).resolves.toBe(true);
  });

  it("does not issue a write after the captured session ends", async () => {
    const fetch = listen();
    await expect(
      writeTeamInferenceSelection(
        group,
        connectionId,
        epoch,
        active,
        AbortSignal.abort(),
      ),
    ).rejects.toMatchObject({ name: "AbortError" });
    expect(fetch).not.toHaveBeenCalled();
  });

  it("can replay an ambiguous rotation from a new page in the same API session", async () => {
    const session = new AbortController();
    const firstPage = new AbortController();
    const secondPage = new AbortController();
    const scope = JSON.stringify([group, connectionId]);
    const credential = "synthetic-key";
    const installed = { ...connection, credentialVersion: id(9) };
    const fetch = listen(json({}, { status: 503 }), json(installed));
    const retry = await bindCredentialRetry(scope, credential);
    teamInferenceRotationRetries(session.signal).set(scope, new Set([retry]));

    await expect(
      writeTeamInferenceKey(
        group,
        connectionId,
        credential,
        retry.id,
        AbortSignal.any([session.signal, firstPage.signal]),
      ),
    ).rejects.toMatchObject({ status: 503 });
    firstPage.abort();

    const pending = teamInferenceRotationRetries(session.signal).get(scope);
    const replay = await bindCredentialRetry(scope, credential, pending);
    await writeTeamInferenceKey(
      group,
      connectionId,
      credential,
      replay.id,
      AbortSignal.any([session.signal, secondPage.signal]),
    );
    expect(
      fetch.mock.calls.map(([request]) =>
        request.headers.get("Idempotency-Key"),
      ),
    ).toEqual([retry.id, retry.id]);
    expect(teamInferenceRotationRetries(signal()).size).toBe(0);
  });

  it("reports a replayed rotation against the refreshed team-owned version", async () => {
    const first = id(10);
    const second = id(11);
    const selection = { supportsTeamOwnedCredential: true, choices: [active] };
    const scope = JSON.stringify([group, connectionId]);
    const original = await bindCredentialRetry(scope, "synthetic-first");
    const pending = new Set([original]);
    const replacement = await bindCredentialRetry(
      scope,
      "synthetic-second",
      pending,
    );
    const replay = await bindCredentialRetry(scope, "synthetic-first", pending);
    const stored = { ...connection, credentialVersion: second };
    const fetch = listen(
      json({}, { status: 503 }),
      json(stored),
      json(stored),
      json(selection),
      json({ ...connection, credentialVersion: first.toUpperCase() }),
      json(stored),
      json(selection),
    );
    const write = (value: string, requestId: string) =>
      writeTeamInferenceKey(group, connectionId, value, requestId, signal());
    await expect(write("synthetic-first", original.id)).rejects.toMatchObject({
      status: 503,
    });
    const currentReceipt = await write("synthetic-second", replacement.id);
    expect(teamKeyReceiptMessage(currentReceipt, await read())).toBe(
      "Key submission recorded. The submitted version matched the team-owned key in the last connection check.",
    );
    const historicalReceipt = await write("synthetic-first", replay.id);
    expect(historicalReceipt).toBe(first);
    expect(teamKeyReceiptMessage(historicalReceipt, await read())).toContain(
      "did not show the submitted version as the team-owned key",
    );
    expect(teamKeyReceiptMessage(historicalReceipt, null)).toContain(
      "could not verify the team-owned key",
    );
    const writes = fetch.mock.calls
      .map(([request]) => request)
      .filter(({ method }) => method === "POST");
    expect(
      writes.map((request) => request.headers.get("Idempotency-Key")),
    ).toEqual([original.id, replacement.id, original.id]);
    expect(replacement.id).not.toBe(original.id);
  });

  it("reuses a key retry only for the same scope and submission and drops it on abort", async () => {
    const session = new AbortController();
    const scope = "fixture-connection/route/epoch";
    const retries = teamInferenceRotationRetries(session.signal);
    const retry = await bindCredentialRetry(scope, "synthetic-key");
    const pending = new Set([retry]);
    retries.set(scope, pending);
    await expect(
      bindCredentialRetry(scope, "synthetic-key", pending),
    ).resolves.toBe(retry);
    await expect(
      bindCredentialRetry(scope + "new", "synthetic-key", pending),
    ).resolves.not.toBe(retry);
    await expect(
      bindCredentialRetry(scope, "other-synthetic-key", pending),
    ).resolves.not.toBe(retry);
    session.abort();
    expect(retries.size).toBe(0);
  });
});
