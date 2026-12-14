// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { afterEach, describe, expect, it, vi } from "vitest";
import { ApiError, apiSessionSignal } from "@/lib/api/client";
import {
  listPlatformInferenceCredentialAssignments,
  listPlatformInferenceCredentials,
  revokePlatformInferenceCredential,
} from "@/lib/api/generated/sdk.gen";
import { zListPlatformInferenceCredentialsResponse } from "@/lib/api/generated/zod.gen";
import {
  credentialRequest,
  credentialWriteRequest,
  platformMetadata,
  readCredentialMetadata,
} from "./platformCredentialApi";

vi.mock("@/lib/env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

afterEach(() => vi.unstubAllGlobals());

describe("platform credential status-only failures", () => {
  const credentialId = "393c0957-796a-4412-bcf6-9823af968134";
  const route = {
    routeId: "synthetic-route",
    routeGeneration: "1",
    evidenceSHA256: "a".repeat(64),
  };

  const read = () =>
    listPlatformInferenceCredentialAssignments({
      ...credentialRequest(apiSessionSignal()),
      path: { credentialId },
    });
  const write = () =>
    revokePlatformInferenceCredential({
      ...credentialWriteRequest(apiSessionSignal()),
      path: { credentialId },
      body: { route },
    });

  it("projects successful credential metadata before it can be cached", async () => {
    const metadata = {
      id: credentialId,
      route,
      label: "Fixture",
      revoked: false,
    };
    vi.stubGlobal("fetch", () =>
      Promise.resolve(
        Response.json([
          {
            ...metadata,
            route: { ...route, vaultLocator: "synthetic marker" },
            providerKey: "synthetic marker",
          },
        ]),
      ),
    );
    const { data } = await listPlatformInferenceCredentials(
      credentialRequest(apiSessionSignal()),
    );
    expect(
      platformMetadata(zListPlatformInferenceCredentialsResponse, data),
    ).toEqual([metadata]);
  });

  it("replaces JSON decoding errors with a fixed message", async () => {
    vi.stubGlobal("fetch", () =>
      Promise.resolve(
        new Response("synthetic private marker", {
          headers: { "Content-Type": "application/json" },
        }),
      ),
    );
    await expect(readCredentialMetadata(read())).rejects.toThrow(
      "Unable to read platform inference metadata",
    );
  });

  it.each([
    { status: 401, request: read },
    { status: 403, request: read },
    { status: 500, request: read },
    { status: 409, request: write },
    { status: 500, request: write },
  ])(
    "discards the original body and reason for HTTP $status",
    async ({ status, request }) => {
      const cancel = vi.fn();
      const original = new Response(
        new ReadableStream({
          start(controller) {
            controller.enqueue(
              new TextEncoder().encode(
                '{"title":"synthetic response marker","detail":"synthetic detail"}',
              ),
            );
          },
          cancel,
        }),
        {
          status,
          statusText: "Synthetic reason",
          headers: {
            "Content-Type": "application/problem+json",
          },
        },
      );
      const readBody = vi.spyOn(original, "text");
      vi.stubGlobal("fetch", () => Promise.resolve(original));

      const pending = request();
      await expect(pending).rejects.toBeInstanceOf(ApiError);
      await expect(pending).rejects.toMatchObject({
        status,
        message: "Request failed",
        detail: undefined,
      });
      expect(readBody).not.toHaveBeenCalled();
      expect(cancel).toHaveBeenCalledOnce();
    },
  );
});
