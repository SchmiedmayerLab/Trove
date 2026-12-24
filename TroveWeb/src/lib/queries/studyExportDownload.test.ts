// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { createHash } from "node:crypto";
import { afterEach, describe, expect, it, vi } from "vitest";
import { setAccessTokenProvider } from "@/lib/api/client";
import type { FrozenExport } from "@/lib/api/generated/types.gen";
import { saveStudyExport } from "./studyExportDownload";

vi.mock("../env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

const sample = new Uint8Array([0, 255, 13, 10]);
const job: FrozenExport = {
  id: "11111111-1111-4111-8111-111111111111",
  studyId: "22222222-2222-4222-8222-222222222222",
  versions: "current",
  capturedAt: "2026-11-25T12:00:00.000000Z",
  status: "ready",
  outputCount: 1,
  byteCount: sample.length,
  recordCount: 1,
  sha256: createHash("sha256").update(sample).digest("hex"),
  codebook: [],
  exclusions: [],
};
const headers = {
  "content-type": "application/octet-stream",
  "cache-control": "no-store",
};

const destination = (write = vi.fn<(chunk: Uint8Array) => void>()) => {
  const close = vi.fn();
  const abort = vi.fn();
  const createWritable = vi.fn(() =>
    Promise.resolve(
      new WritableStream({
        write(chunk: Uint8Array) {
          write(chunk);
        },
        close,
        abort,
      }),
    ),
  );
  const choose = vi.fn(() => Promise.resolve({ createWritable }));
  vi.stubGlobal("window", { showSaveFilePicker: choose });
  return { close, abort, choose, createWritable, write };
};

afterEach(() => {
  setAccessTokenProvider(undefined);
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

const save = (exportJob = job, signal = new AbortController().signal) =>
  saveStudyExport(job.studyId, exportJob, signal, () => undefined);

describe("verified archive saves", () => {
  it("uses the authenticated endpoint and reports progress before committing", async () => {
    const target = destination();
    const fetch = vi.fn((request: Request) => {
      expect(request.url).toBe(
        `https://api.example.test/api/v0/studies/${job.studyId}/exports/${job.id}/download`,
      );
      expect(request.cache).toBe("no-store");
      expect(request.redirect).toBe("error");
      expect(request.headers.get("authorization")).toBe(
        "Bearer synthetic-token",
      );
      return Promise.resolve(new Response(sample, { headers }));
    });
    const progress = vi.fn(() => expect(target.close).not.toHaveBeenCalled());
    const finalizing = vi.fn(() => expect(target.close).not.toHaveBeenCalled());
    vi.stubGlobal("fetch", fetch);
    setAccessTokenProvider(() => Promise.resolve("synthetic-token"));

    await expect(
      saveStudyExport(
        job.studyId,
        job,
        new AbortController().signal,
        progress,
        finalizing,
      ),
    ).resolves.toBe("saved");
    expect(target.choose).toHaveBeenCalledBefore(fetch);
    expect(target.write).toHaveBeenCalledExactlyOnceWith(sample);
    expect(progress).toHaveBeenLastCalledWith(BigInt(sample.length));
    expect(finalizing).toHaveBeenCalledAfter(progress);
    expect(target.close).toHaveBeenCalledOnce();
    expect(target.abort).not.toHaveBeenCalled();
  });

  it.each([
    sample.slice(1),
    new Uint8Array([1, 2, 3, 4, 5]),
    new Uint8Array(4),
  ])(
    "rejects truncated, oversized, or wrong-checksum streams without committing",
    async (bytes) => {
      const target = destination();
      vi.stubGlobal("fetch", () =>
        Promise.resolve(new Response(bytes, { headers })),
      );
      await expect(save()).rejects.toThrow("does not match");
      expect(target.close).not.toHaveBeenCalled();
      expect(target.abort).toHaveBeenCalledOnce();
    },
  );

  it("never opens a file stream when headers describe a different resource", async () => {
    const target = destination();
    vi.stubGlobal("fetch", () =>
      Promise.resolve(
        new Response(sample, {
          headers: { ...headers, "content-length": "1" },
        }),
      ),
    );
    await expect(save()).rejects.toThrow("does not match");
    expect(target.createWritable).not.toHaveBeenCalled();
  });

  it("aborts the file stream when the user cancels or their session is replaced", async () => {
    for (const reason of ["cancel", "session"]) {
      const controller = new AbortController();
      const target = destination(
        vi.fn(() => {
          if (reason === "cancel") controller.abort();
          else
            setAccessTokenProvider(() => Promise.resolve("different-session"));
        }),
      );
      vi.stubGlobal("fetch", () =>
        Promise.resolve(new Response(sample, { headers })),
      );
      await expect(save(job, controller.signal)).rejects.toMatchObject({
        name: "AbortError",
      });
      expect(target.close).not.toHaveBeenCalled();
      expect(target.abort).toHaveBeenCalledOnce();
    }
  });

  it("cannot switch accounts while waiting for the save picker", async () => {
    let choose!: (handle: object) => void;
    const chosen = new Promise<object>((resolve) => {
      choose = resolve;
    });
    vi.stubGlobal("window", { showSaveFilePicker: () => chosen });
    const fetch = vi.fn();
    vi.stubGlobal("fetch", fetch);
    setAccessTokenProvider(() => Promise.resolve("first-account"));
    const pending = save();
    setAccessTokenProvider(() => Promise.resolve("new-account"));
    choose({});
    await expect(pending).rejects.toMatchObject({ name: "AbortError" });
    expect(fetch).not.toHaveBeenCalled();
  });

  // The archive must exceed the 64 MiB fallback, and the save hashes every
  // byte with the JavaScript SHA-256 from @noble/hashes. V8 coverage slows that
  // hashing about 15 times (0.2 s to 3.6 s), so the default 5 s timeout fails
  // in a loaded parallel coverage run.
  it("saves an archive above the fallback memory budget in bounded chunks", async () => {
    const chunk = new Uint8Array(1024 * 1024).fill(15);
    const count = 65;
    const digest = createHash("sha256");
    for (let index = 0; index < count; index++) digest.update(chunk);
    let written = 0;
    const target = destination(
      vi.fn((bytes) => {
        expect(bytes.byteLength).toBe(chunk.byteLength);
        written += bytes.byteLength;
      }),
    );
    let remaining = count;
    const content = new ReadableStream<Uint8Array>({
      pull(controller) {
        controller.enqueue(chunk);
        if (--remaining === 0) controller.close();
      },
    });
    vi.stubGlobal("fetch", () =>
      Promise.resolve(new Response(content, { headers })),
    );
    await save({
      ...job,
      byteCount: count * chunk.byteLength,
      sha256: digest.digest("hex"),
    });
    expect(target.close).toHaveBeenCalledOnce();
    expect(written).toBe(count * chunk.byteLength);
  }, 30_000);

  it.each(["studyId", "id"] as const)(
    "rejects an invalid %s before opening the picker or authenticating",
    async (field) => {
      const target = destination();
      const fetch = vi.fn();
      const token = vi.fn(() => Promise.resolve("synthetic-token"));
      vi.stubGlobal("fetch", fetch);
      setAccessTokenProvider(token);
      const id = "../other?resource=export";
      await expect(
        saveStudyExport(
          field === "studyId" ? id : job.studyId,
          { ...job, [field]: id },
          new AbortController().signal,
          () => undefined,
        ),
      ).rejects.toThrow();
      expect(target.choose).not.toHaveBeenCalled();
      expect(token).not.toHaveBeenCalled();
      expect(fetch).not.toHaveBeenCalled();
    },
  );

  it("rejects a queued export before opening the picker or fetching", async () => {
    const target = destination();
    const fetch = vi.fn();
    vi.stubGlobal("fetch", fetch);
    await expect(save({ ...job, status: "queued" })).rejects.toThrow();
    expect(target.choose).not.toHaveBeenCalled();
    expect(fetch).not.toHaveBeenCalled();
  });

  it("rechecks cancellation when finalization is announced before closing", async () => {
    const target = destination();
    const controller = new AbortController();
    vi.stubGlobal("fetch", () =>
      Promise.resolve(new Response(sample, { headers })),
    );
    await expect(
      saveStudyExport(
        job.studyId,
        job,
        controller.signal,
        () => undefined,
        () => controller.abort(),
      ),
    ).rejects.toMatchObject({ name: "AbortError" });
    expect(target.close).not.toHaveBeenCalled();
    expect(target.abort).toHaveBeenCalledOnce();
  });
});
