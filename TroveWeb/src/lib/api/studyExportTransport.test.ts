// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { afterEach, describe, expect, it, vi } from "vitest";
import { ApiError, setAccessTokenProvider } from "./client";
import {
  createStudyExport,
  downloadStudyExport,
  executeStudyExport,
  getStudyExport,
  getStudyExportPage,
} from "./generated/sdk.gen";

vi.mock("../env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

const path = {
  studyId: "22222222-2222-4222-8222-222222222222",
  exportId: "11111111-1111-4111-8111-111111111111",
};
const manifest = {
  id: path.exportId,
  studyId: path.studyId,
  versions: "current",
  capturedAt: "2026-11-25T12:00:00Z",
  status: "queued",
  outputCount: 0,
  codebook: ["é"],
  exclusions: [],
};
const create = (studyId = path.studyId) =>
  createStudyExport({
    throwOnError: true,
    path: { studyId },
    body: { requestId: path.exportId, versions: "current" },
  });
const read = (ids = path) => getStudyExport({ throwOnError: true, path: ids });
const execute = (ids = path) =>
  executeStudyExport({ throwOnError: true, path: ids });
const records = (ids = path) =>
  getStudyExportPage({ throwOnError: true, path: ids });
const download = (ids = path) =>
  downloadStudyExport({ throwOnError: true, path: ids, parseAs: "stream" });
const manifestCalls = { create, read, execute };
const archiveCalls = { ...manifestCalls, records, download };
const manifestBudget = 1024 * 1024;
const pageBudget = 96 * 1024 * 1024;
const errorBudget = 64 * 1024;

const openBody = (chunks: Array<Uint8Array<ArrayBuffer>>) => {
  const pull = vi.fn((controller: ReadableStreamDefaultController) => {
    const chunk = chunks.shift();
    if (!chunk) throw new Error("Unexpected body read");
    controller.enqueue(chunk);
  });
  const cancel = vi.fn();
  const body = new ReadableStream<Uint8Array<ArrayBuffer>>(
    { pull, cancel },
    { highWaterMark: 0 },
  );
  return { body, pull, cancel };
};

afterEach(() => {
  setAccessTokenProvider(undefined);
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

describe("archive JSON byte limits", () => {
  it.each(Object.entries(manifestCalls))(
    "limits a successful %s with an under-reported length before decoding",
    async (_, request) => {
      const { body, cancel, pull } = openBody([
        new Uint8Array(manifestBudget),
        new Uint8Array(1),
      ]);
      vi.stubGlobal("fetch", () =>
        Promise.resolve(
          new Response(body, { headers: { "content-length": "1" } }),
        ),
      );
      const decode = vi.spyOn(Response.prototype, "text");
      await expect(request()).rejects.toThrow("exceeds its byte limit");
      expect(pull).toHaveBeenCalledTimes(2);
      expect(cancel).toHaveBeenCalledOnce();
      expect(decode).not.toHaveBeenCalled();
    },
  );

  it("reads a manifest at the exact UTF-8 byte limit", async () => {
    const json = JSON.stringify(manifest);
    const encoded = new TextEncoder().encode(json);
    const body = json + " ".repeat(manifestBudget - encoded.length);
    vi.stubGlobal("fetch", () =>
      Promise.resolve(
        new Response(body, { headers: { "content-type": "application/json" } }),
      ),
    );
    const { data } = await read();
    expect(data).toEqual(manifest);
  });

  it("decodes a record page above the manifest budget", async () => {
    const page = { exportId: path.exportId, members: [] };
    vi.stubGlobal("fetch", () =>
      Promise.resolve(
        new Response(JSON.stringify(page) + " ".repeat(manifestBudget), {
          headers: { "content-type": "application/json" },
        }),
      ),
    );
    const { data } = await records();
    expect(data).toEqual(page);
  });

  it("cancels a record page above 96 MiB before decoding", async () => {
    const chunk = new Uint8Array(manifestBudget);
    const { body, cancel, pull } = openBody([
      ...Array<Uint8Array<ArrayBuffer>>(pageBudget / chunk.byteLength).fill(
        chunk,
      ),
      new Uint8Array(1),
    ]);
    vi.stubGlobal("fetch", () =>
      Promise.resolve(
        new Response(body, { headers: { "content-length": "1" } }),
      ),
    );
    const decode = vi.spyOn(Response.prototype, "text");
    await expect(records()).rejects.toThrow("exceeds its byte limit");
    expect(pull).toHaveBeenCalledTimes(pageBudget / chunk.byteLength + 1);
    expect(cancel).toHaveBeenCalledOnce();
    expect(decode).not.toHaveBeenCalled();
  });

  it.each(Object.entries(archiveCalls))(
    "limits a %s error without a length before decoding",
    async (_, request) => {
      const { body, cancel, pull } = openBody([
        new Uint8Array(errorBudget),
        new Uint8Array(1),
      ]);
      vi.stubGlobal("fetch", () =>
        Promise.resolve(
          new Response(body, { status: 403, statusText: "Forbidden" }),
        ),
      );
      const decode = vi.spyOn(Response.prototype, "text");
      await expect(request()).rejects.toMatchObject({
        name: "ApiError",
        status: 403,
        message: "Forbidden",
      });
      expect(pull).toHaveBeenCalledTimes(2);
      expect(cancel).toHaveBeenCalledOnce();
      expect(decode).not.toHaveBeenCalled();
    },
  );

  it("rejects an over-budget declared length without pulling the body", async () => {
    const { body, cancel, pull } = openBody([]);
    vi.stubGlobal("fetch", () =>
      Promise.resolve(
        new Response(body, {
          headers: { "content-length": String(manifestBudget + 1) },
        }),
      ),
    );
    await expect(read()).rejects.toThrow("exceeds its byte limit");
    expect(pull).not.toHaveBeenCalled();
    expect(cancel).toHaveBeenCalledOnce();
  });

  it("preserves bounded Problem Details on a download error", async () => {
    vi.stubGlobal("fetch", () =>
      Promise.resolve(
        new Response(
          JSON.stringify({
            title: "Export revoked",
            detail: "The current session may no longer access the export.",
          }),
          { status: 403 },
        ),
      ),
    );
    await expect(download()).rejects.toBeInstanceOf(ApiError);
    await expect(download()).rejects.toMatchObject({
      status: 403,
      message: "Export revoked",
      detail: "The current session may no longer access the export.",
    });
  });

  it("cancels a stalled JSON body when the session ends", async () => {
    let start!: () => void;
    const started = new Promise<void>((resolve) => {
      start = resolve;
    });
    const cancel = vi.fn();
    const body = new ReadableStream(
      { pull: () => start(), cancel },
      {
        highWaterMark: 0,
      },
    );
    vi.stubGlobal("fetch", () => Promise.resolve(new Response(body)));
    const pending = expect(read()).rejects.toMatchObject({
      name: "AbortError",
    });
    await started;
    setAccessTokenProvider(undefined);
    await pending;
    expect(cancel).toHaveBeenCalledOnce();
  });
});

describe("archive success statuses", () => {
  it.each(Object.entries(archiveCalls))(
    "rejects a partial %s response before pulling its body",
    async (_, request) => {
      const { body, cancel, pull } = openBody([]);
      vi.stubGlobal("fetch", () =>
        Promise.resolve(new Response(body, { status: 206 })),
      );
      await expect(request()).rejects.toThrow(
        "Unexpected export response status (206)",
      );
      expect(pull).not.toHaveBeenCalled();
      expect(cancel).toHaveBeenCalledOnce();
    },
  );

  it("rejects a bodyless 204", async () => {
    vi.stubGlobal("fetch", () =>
      Promise.resolve(new Response(null, { status: 204 })),
    );
    await expect(records()).rejects.toThrow(
      "Unexpected export response status (204)",
    );
  });
});

describe("archive route validation", () => {
  it("validates the study route and export UUID before authentication or fetch", async () => {
    const fetch = vi.fn();
    const token = vi.fn(() => Promise.resolve("synthetic-token"));
    vi.stubGlobal("fetch", fetch);
    setAccessTokenProvider(token);
    const invalid = "../other?resource=export";
    await expect(create(invalid)).rejects.toThrow();
    for (const request of [read, execute, records, download]) {
      await expect(request({ ...path, studyId: invalid })).rejects.toThrow();
      await expect(request({ ...path, exportId: invalid })).rejects.toThrow();
    }
    expect(token).not.toHaveBeenCalled();
    expect(fetch).not.toHaveBeenCalled();
  });
});
