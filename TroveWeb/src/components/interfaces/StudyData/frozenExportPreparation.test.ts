// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  ApiError,
  apiSessionSignal,
  setAccessTokenProvider,
} from "@/lib/api/client";
import type {
  FrozenExport,
  FrozenExportScope,
} from "@/lib/api/generated/types.gen";
import type { ExportManifest } from "@/lib/api/studyExportTransport";
import {
  exportRequestFailure,
  followExportPreparation,
} from "./frozenExportPreparation";

vi.mock("@/lib/env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

const scope: FrozenExportScope = {
  tasksAndQuestionnaires: false,
  allMeasurements: true,
  clinicalDocuments: true,
  start: "2026-11-24T12:00:00.123456Z",
  subjectIds: [],
};
const captured: FrozenExport = {
  id: "11111111-1111-4111-8111-111111111111",
  studyId: "22222222-2222-4222-8222-222222222222",
  versions: "history",
  capturedAt: "2026-11-25T12:00:00Z",
  status: "queued",
  preparation: "awaiting",
  scope,
  outputCount: 0,
  codebook: [],
  exclusions: [],
};
const queued: FrozenExport = { ...captured, preparation: "queued" };
const ready: FrozenExport = {
  ...captured,
  status: "ready",
  preparation: undefined,
};

const serve = (...manifests: Array<Partial<FrozenExport>>) => {
  const fetch = vi.fn<(request: Request) => Promise<Response>>();
  for (const manifest of manifests)
    fetch.mockResolvedValueOnce(Response.json(manifest));
  vi.stubGlobal("fetch", fetch);
  return fetch;
};

describe("following frozen export preparation", () => {
  beforeEach(() => vi.useFakeTimers());
  afterEach(() => {
    setAccessTokenProvider(undefined);
    vi.useRealTimers();
    vi.unstubAllGlobals();
  });

  it("preserves a ready manifest byte count across JSON decoding", async () => {
    const body = JSON.stringify({ ...ready, byteCount: 123 }).replace(
      '"byteCount":123',
      '"byteCount":9007199254740993',
    );
    vi.stubGlobal("fetch", () =>
      Promise.resolve(
        new Response(body, { headers: { "Content-Type": "application/json" } }),
      ),
    );
    const manifest = vi.fn();
    await followExportPreparation(captured, true, apiSessionSignal(), manifest);
    expect(manifest).toHaveBeenCalledWith(
      expect.objectContaining({ byteCount: 9007199254740993n }),
    );
  });

  it("submits once and reads only after the poll interval until ready", async () => {
    const fetch = serve(queued, { ...queued, preparation: "preparing" }, ready);
    const manifest = vi.fn<(job: ExportManifest) => void>();
    const pending = followExportPreparation(
      captured,
      true,
      apiSessionSignal(),
      manifest,
    );
    await vi.advanceTimersByTimeAsync(9_999);
    expect(fetch).toHaveBeenCalledTimes(1);
    const [submission] = fetch.mock.calls[0];
    expect(submission.method).toBe("POST");
    expect(new URL(submission.url).search).toBe("?background=true");
    expect(manifest).toHaveBeenLastCalledWith(queued);

    await vi.advanceTimersByTimeAsync(10_001);
    await pending;
    expect(fetch.mock.calls.map(([request]) => request.method)).toEqual([
      "POST",
      "GET",
      "GET",
    ]);
    expect(
      manifest.mock.calls.map(([job]) => job.preparation ?? job.status),
    ).toEqual(["queued", "preparing", "ready"]);
    await vi.advanceTimersByTimeAsync(30_000);
    expect(fetch).toHaveBeenCalledTimes(3);
  });

  it("resumes an active manifest without resubmitting and stops when blocked", async () => {
    const blocked = { ...queued, preparation: "blocked" } as const;
    const fetch = serve(blocked);
    const manifest = vi.fn<(job: ExportManifest) => void>();
    const pending = followExportPreparation(
      queued,
      false,
      apiSessionSignal(),
      manifest,
    );
    await vi.advanceTimersByTimeAsync(30_000);
    await pending;
    expect(fetch).toHaveBeenCalledTimes(1);
    expect(fetch.mock.calls[0][0].method).toBe("GET");
    expect(manifest).toHaveBeenCalledExactlyOnceWith(blocked);
  });

  it("repeats a status request that is refused as busy, but not without end", async () => {
    const busy = () => Response.json({ status: 503 }, { status: 503 });
    const fetch = serve(queued);
    fetch
      .mockResolvedValueOnce(busy())
      .mockResolvedValueOnce(busy())
      .mockResolvedValueOnce(Response.json(queued))
      .mockImplementation(() => Promise.resolve(busy()));
    const manifest = vi.fn<(job: ExportManifest) => void>();
    const refused = expect(
      followExportPreparation(captured, true, apiSessionSignal(), manifest),
    ).rejects.toMatchObject({ status: 503 });
    await vi.advanceTimersByTimeAsync(30_000);
    expect(manifest).toHaveBeenCalledTimes(2);
    await vi.advanceTimersByTimeAsync(3_600_000);
    await refused;
    expect(fetch).toHaveBeenCalledTimes(4 + 91);
  });

  it.each([401, 500])(
    "ends after a status request with HTTP %s",
    async (status) => {
      const fetch = serve(queued);
      fetch.mockResolvedValueOnce(Response.json({ status }, { status }));
      const refused = expect(
        followExportPreparation(captured, true, apiSessionSignal(), vi.fn()),
      ).rejects.toMatchObject({ status });
      await vi.advanceTimersByTimeAsync(30_000);
      await refused;
      expect(fetch).toHaveBeenCalledTimes(2);
    },
  );

  it("stops immediately when submission returns blocked", async () => {
    const blocked = { ...queued, preparation: "blocked" } as const;
    const fetch = serve(blocked);
    const manifest = vi.fn<(job: ExportManifest) => void>();
    await followExportPreparation(captured, true, apiSessionSignal(), manifest);
    await vi.advanceTimersByTimeAsync(30_000);
    expect(fetch).toHaveBeenCalledTimes(1);
    expect(manifest).toHaveBeenCalledExactlyOnceWith(blocked);
  });

  it("surfaces an unexpected awaiting receipt without polling", async () => {
    const fetch = serve(captured);
    const manifest = vi.fn<(job: ExportManifest) => void>();
    await expect(
      followExportPreparation(captured, true, apiSessionSignal(), manifest),
    ).rejects.toThrow("unexpected export manifest");
    await vi.advanceTimersByTimeAsync(30_000);
    expect(fetch).toHaveBeenCalledTimes(1);
    expect(manifest).not.toHaveBeenCalled();
  });

  it("cancels pending polls when the access session changes", async () => {
    const fetch = serve(queued);
    const manifest = vi.fn<(job: ExportManifest) => void>();
    const pending = followExportPreparation(
      captured,
      true,
      apiSessionSignal(),
      manifest,
    );
    const aborted = expect(pending).rejects.toMatchObject({
      name: "AbortError",
    });
    await vi.advanceTimersByTimeAsync(0);
    setAccessTokenProvider(undefined);
    await aborted;
    await vi.advanceTimersByTimeAsync(30_000);
    expect(fetch).toHaveBeenCalledTimes(1);
    expect(manifest).toHaveBeenCalledTimes(1);
  });

  it.each([
    { id: captured.studyId },
    { studyId: captured.id },
    { versions: "current" },
    { versions: undefined },
    { scope: { ...scope, subjectIds: undefined } },
    { scope: { ...scope, start: "2026-11-24T12:00:00.123457Z" } },
  ] satisfies Array<Partial<FrozenExport>>)(
    "rejects a changed or missing receipt field %j during polling",
    async (change) => {
      const fetch = serve(queued, { ...ready, ...change });
      const manifest = vi.fn<(job: ExportManifest) => void>();
      const pending = followExportPreparation(
        captured,
        true,
        apiSessionSignal(),
        manifest,
      );
      const rejected = expect(pending).rejects.toThrow();
      await vi.advanceTimersByTimeAsync(30_000);
      await rejected;
      expect(fetch).toHaveBeenCalledTimes(2);
      expect(manifest).toHaveBeenCalledExactlyOnceWith(queued);
    },
  );
});

describe("a failed export request", () => {
  const failure = (status: number) =>
    exportRequestFailure(
      new ApiError({
        title: "sensitive-title",
        status,
        detail: "sensitive-detail",
      }),
    );

  it.each([429, 500, 503])(
    "keeps the displayed manifest after HTTP %s",
    (status) => {
      expect(failure(status).keepsManifest).toBe(true);
    },
  );

  it.each([401, 403, 404])("clears the manifest after HTTP %s", (status) => {
    expect(failure(status).keepsManifest).toBe(false);
  });

  it("keeps the manifest when the server is unreachable and clears an unusable one", () => {
    expect(
      exportRequestFailure(new TypeError("Failed to fetch")).keepsManifest,
    ).toBe(true);
    expect(exportRequestFailure(new Error("invalid")).keepsManifest).toBe(
      false,
    );
  });

  it("explains each status without response text", () => {
    const messages = [401, 403, 404, 429, 503].map(
      (status) => failure(status).message,
    );
    expect(new Set(messages).size).toBe(messages.length);
    expect(messages.join()).not.toContain("sensitive");
  });
});
