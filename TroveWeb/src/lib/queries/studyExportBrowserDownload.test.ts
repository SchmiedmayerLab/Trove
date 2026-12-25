// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { afterEach, expect, it, vi } from "vitest";
import { setAccessTokenProvider } from "@/lib/api/client";
import type { FrozenExport } from "@/lib/api/generated/types.gen";
import { saveStudyExport } from "./studyExportDownload";

vi.mock("../env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

const studyId = "22222222-2222-4222-8222-222222222222";
const exportId = "11111111-1111-4111-8111-111111111111";
const downloadId = "33333333-3333-4333-8333-333333333333";
const capability = "c".repeat(64);
const base = `https://api.example.test/api/v0/studies/${studyId}/exports/${exportId}/browser-downloads`;
const job: FrozenExport = {
  id: exportId,
  studyId,
  status: "ready",
  byteCount: 65 * 1024 * 1024,
  sha256: "a".repeat(64),
  capturedAt: "2026-11-25T12:00:00.000Z",
  versions: "current",
  outputCount: 1,
  codebook: [],
  exclusions: [],
};

const fixture = (
  state: "ready" | "failed" | "streaming" = "ready",
  release = () => Promise.resolve(new Response(null, { status: 204 })),
  byteCount = String(job.byteCount),
  bytesSent = "65000000",
  progress = () => Promise.resolve<Response | undefined>(undefined),
) => {
  vi.useFakeTimers();
  vi.stubGlobal("window", {});
  const input = { type: "", name: "", value: "" };
  interface Frame {
    name: string;
    remove: () => void;
  }
  const frames = new Set<Frame>();
  const newFrame = () => {
    const frame = { name: "", remove: vi.fn(() => frames.delete(frame)) };
    return frame;
  };
  const frame = newFrame();
  let firstFrame = true;
  let grantId = downloadId;
  let attempts = 0;
  let accepted = false;
  let completed = false;
  const form = {
    append: vi.fn(),
    submit: vi.fn(),
    remove: vi.fn(),
    action: "",
    method: "",
    target: "",
  };
  vi.stubGlobal("document", {
    createElement: (tag: string) => {
      if (tag === "iframe") {
        if (!firstFrame) return newFrame();
        firstFrame = false;
        return frame;
      }
      return tag === "form" ? form : input;
    },
    body: { append: (target: Frame) => frames.add(target) },
  });
  const fetchMock = vi.fn(
    async (value: RequestInfo | URL, init?: RequestInit) => {
      const request =
        value instanceof Request ? value : new Request(value, init);
      expect(new URL(request.url).search).toBe("");
      if (request.url === base + "/cancel") {
        expect(request.headers.get("authorization")).toBeNull();
        expect(await request.text()).toBe(`capability=${capability}`);
        expect(request.keepalive).toBe(true);
        return new Response(null, { status: 204 });
      }
      expect(request.headers.get("authorization")).toBe(
        "Bearer initiating-session",
      );
      if (request.url === base && request.method === "POST") {
        expect(await request.json()).toEqual({
          byteCount,
          sha256: job.sha256,
        });
        attempts += 1;
        grantId = downloadId.slice(0, -2) + String(attempts).padStart(2, "0");
        accepted = false;
        completed = false;
        return Response.json({ downloadId: grantId, capability });
      }
      if (request.url === `${base}/${grantId}` && request.method === "GET")
        return (
          (await progress()) ??
          Response.json({
            state: accepted ? "released" : state,
            bytesSent: accepted && completed ? byteCount : bytesSent,
          })
        );
      if (
        request.url === `${base}/${grantId}/release` &&
        request.method === "POST"
      ) {
        const response = await release();
        accepted = response.status === 204;
        return response;
      }
      throw new Error("Unexpected request");
    },
  );
  vi.stubGlobal("fetch", fetchMock);
  setAccessTokenProvider(() => Promise.resolve("initiating-session"));
  return {
    fetchMock,
    form,
    frame,
    frames,
    input,
    complete: () => {
      completed = true;
    },
  };
};

afterEach(() => {
  setAccessTokenProvider(undefined);
  vi.useRealTimers();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

it("sends the capability in the native POST body and releases a large archive through the authenticated control path", async () => {
  const { fetchMock, form, frame, input } = fixture();
  const progress = vi.fn();
  const pending = expect(
    saveStudyExport(studyId, job, new AbortController().signal, progress),
  ).resolves.toBe("requested");
  await vi.advanceTimersByTimeAsync(750);
  await pending;
  expect(form.action).toBe(base + "/attachment");
  expect(form.method).toBe("post");
  expect(form.target).toBe(frame.name);
  expect(input).toMatchObject({
    type: "hidden",
    name: "capability",
    value: capability,
  });
  expect(form.submit).toHaveBeenCalledOnce();
  expect(form.remove).toHaveBeenCalledOnce();
  expect(frame.remove).not.toHaveBeenCalled();
  expect(progress).toHaveBeenCalledExactlyOnceWith(65_000_000n);
  expect(fetchMock).toHaveBeenCalledTimes(3);
});

it("accepts a browser 204 with an empty response stream", async () => {
  const response = new Response(new Uint8Array());
  vi.spyOn(response, "status", "get").mockReturnValue(204);
  const { fetchMock } = fixture("ready", () => Promise.resolve(response));
  const pending = expect(
    saveStudyExport(studyId, job, new AbortController().signal, vi.fn()),
  ).resolves.toBe("requested");
  await vi.advanceTimersByTimeAsync(750);
  await pending;
  expect(fetchMock).toHaveBeenCalledTimes(3);
});

it("cancels with the original capability and never releases using a replacement account", async () => {
  const { fetchMock, frame } = fixture();
  const pending = expect(
    saveStudyExport(studyId, job, new AbortController().signal, vi.fn(), () => {
      setAccessTokenProvider(() => Promise.resolve("replacement"));
    }),
  ).rejects.toMatchObject({ name: "AbortError" });
  await vi.advanceTimersByTimeAsync(750);
  await pending;
  expect(fetchMock).toHaveBeenCalledTimes(3);
  expect(fetchMock.mock.lastCall?.[0]).toBe(base + "/cancel");
  expect(frame.remove).toHaveBeenCalledOnce();
});

it("cancels when the held archive fails integrity verification", async () => {
  const { fetchMock } = fixture("failed");
  const pending = expect(
    saveStudyExport(studyId, job, new AbortController().signal, vi.fn()),
  ).rejects.toThrow("verification");
  await vi.advanceTimersByTimeAsync(750);
  await pending;
  expect(fetchMock.mock.lastCall?.[0]).toBe(base + "/cancel");
});

it("cancels an in-flight release and leaves an already accepted attachment with the browser", async () => {
  let accept: ((response: Response) => void) | undefined;
  const response = new Promise<Response>((resolve) => {
    accept = resolve;
  });
  const { fetchMock, frame } = fixture("ready", () => response);
  const pending = expect(
    saveStudyExport(studyId, job, new AbortController().signal, vi.fn()),
  ).rejects.toMatchObject({ name: "AbortError" });
  await vi.advanceTimersByTimeAsync(750);
  expect(fetchMock).toHaveBeenCalledTimes(3);
  setAccessTokenProvider(() => Promise.resolve("replacement"));
  accept?.(new Response(null, { status: 204 }));
  await pending;
  expect(fetchMock.mock.lastCall?.[0]).toBe(base + "/cancel");
  expect(frame.remove).not.toHaveBeenCalled();
});

const unavailable = () =>
  Promise.resolve(
    Response.json(
      { title: "Service Busy", status: 503 },
      {
        status: 503,
        headers: { "Content-Type": "application/problem+json" },
      },
    ),
  );

it("repeats a release that the server refused as busy and keeps the transfer", async () => {
  const release = vi
    .fn(() => Promise.resolve(new Response(null, { status: 204 })))
    .mockImplementationOnce(unavailable)
    .mockImplementationOnce(unavailable);
  const { fetchMock, frame } = fixture("ready", release);
  const pending = expect(
    saveStudyExport(studyId, job, new AbortController().signal, vi.fn()),
  ).resolves.toBe("requested");
  await vi.advanceTimersByTimeAsync(750 + 9_999);
  expect(release).toHaveBeenCalledOnce();
  await vi.advanceTimersByTimeAsync(10_001);
  await pending;
  expect(release).toHaveBeenCalledTimes(3);
  expect(fetchMock).not.toHaveBeenCalledWith(
    base + "/cancel",
    expect.anything(),
  );
  expect(frame.remove).not.toHaveBeenCalled();
});

it("asks for progress soon after the start and then every five seconds", async () => {
  const progress = vi
    .fn(() => Promise.resolve<Response | undefined>(undefined))
    .mockImplementationOnce(() =>
      Promise.resolve(Response.json({ state: "streaming", bytesSent: "1" })),
    );
  fixture("ready", undefined, undefined, undefined, progress);
  const pending = expect(
    saveStudyExport(studyId, job, new AbortController().signal, vi.fn()),
  ).resolves.toBe("requested");
  await vi.advanceTimersByTimeAsync(750);
  expect(progress).toHaveBeenCalledOnce();
  await vi.advanceTimersByTimeAsync(4_999);
  expect(progress).toHaveBeenCalledOnce();
  await vi.advanceTimersByTimeAsync(1);
  await pending;
  expect(progress).toHaveBeenCalledTimes(2);
});

it("keeps the transfer while its progress is refused as busy", async () => {
  const progress = vi
    .fn(() => Promise.resolve<Response | undefined>(undefined))
    .mockImplementationOnce(unavailable);
  const { fetchMock } = fixture(
    "ready",
    undefined,
    undefined,
    undefined,
    progress,
  );
  const pending = expect(
    saveStudyExport(studyId, job, new AbortController().signal, vi.fn()),
  ).resolves.toBe("requested");
  await vi.advanceTimersByTimeAsync(750 + 9_999);
  expect(progress).toHaveBeenCalledOnce();
  await vi.advanceTimersByTimeAsync(1);
  await pending;
  expect(progress).toHaveBeenCalledTimes(2);
  expect(fetchMock).not.toHaveBeenCalledWith(
    base + "/cancel",
    expect.anything(),
  );
});

it("cancels while it waits to repeat a release", async () => {
  const release = vi.fn(unavailable);
  const { fetchMock } = fixture("ready", release);
  const controller = new AbortController();
  const pending = expect(
    saveStudyExport(studyId, job, controller.signal, vi.fn()),
  ).rejects.toMatchObject({ name: "AbortError" });
  await vi.advanceTimersByTimeAsync(5_750);
  controller.abort();
  await pending;
  expect(release).toHaveBeenCalledOnce();
  expect(fetchMock.mock.lastCall?.[0]).toBe(base + "/cancel");
});

it("cancels when the server stays busy", async () => {
  const release = vi.fn(unavailable);
  const { fetchMock } = fixture("ready", release);
  const pending = expect(
    saveStudyExport(studyId, job, new AbortController().signal, vi.fn()),
  ).rejects.toMatchObject({ status: 503 });
  await vi.advanceTimersByTimeAsync(750 + 60 * 10_000);
  await pending;
  expect(release).toHaveBeenCalledTimes(61);
  expect(fetchMock.mock.lastCall?.[0]).toBe(base + "/cancel");
});

it("releases a verified archive whose held byte would round away as a Number", async () => {
  const byteCount = 9007199254740993n;
  const { fetchMock } = fixture(
    "ready",
    undefined,
    byteCount.toString(),
    (byteCount - 1n).toString(),
  );
  const progress = vi.fn();
  const pending = expect(
    saveStudyExport(
      studyId,
      { ...job, byteCount },
      new AbortController().signal,
      progress,
    ),
  ).resolves.toBe("requested");
  await vi.advanceTimersByTimeAsync(750);
  await pending;
  expect(progress).toHaveBeenCalledExactlyOnceWith(byteCount - 1n);
  expect(fetchMock).toHaveBeenCalledTimes(3);
});

it("cancels when release returns a success status other than 204", async () => {
  const { fetchMock } = fixture("ready", () =>
    Promise.resolve(Response.json({})),
  );
  const pending = expect(
    saveStudyExport(studyId, job, new AbortController().signal, vi.fn()),
  ).rejects.toThrow("Unexpected export response status");
  await vi.advanceTimersByTimeAsync(750);
  await pending;
  expect(fetchMock.mock.lastCall?.[0]).toBe(base + "/cancel");
});

it("cancels once while streaming and never requests the final release", async () => {
  const { fetchMock, frame } = fixture("streaming");
  const controller = new AbortController();
  const pending = expect(
    saveStudyExport(studyId, job, controller.signal, () => controller.abort()),
  ).rejects.toMatchObject({ name: "AbortError" });
  await vi.advanceTimersByTimeAsync(750);
  await pending;
  expect(fetchMock).toHaveBeenCalledTimes(3);
  expect(fetchMock.mock.lastCall?.[0]).toBe(base + "/cancel");
  expect(frame.remove).toHaveBeenCalledOnce();
});

it("reclaims repeated successful targets only after the server accounts for the tail", async () => {
  const { fetchMock, frames, complete } = fixture();
  for (let repeat = 0; repeat < 4; repeat += 1) {
    const pending = saveStudyExport(
      studyId,
      job,
      new AbortController().signal,
      vi.fn(),
    );
    await vi.advanceTimersByTimeAsync(750);
    await expect(pending).resolves.toBe("requested");
    expect(frames.size).toBe(1);
    await vi.advanceTimersByTimeAsync(750);
    expect(frames.size).toBe(1);
    complete();
    await vi.advanceTimersByTimeAsync(5_000);
    expect(frames.size).toBe(0);
  }
  expect(
    fetchMock.mock.calls.some(([request]) => request === base + "/cancel"),
  ).toBe(false);
});

it("removes a released target although a progress request was refused as busy", async () => {
  const progress = vi
    .fn(() => Promise.resolve<Response | undefined>(undefined))
    .mockImplementationOnce(() => Promise.resolve(undefined))
    .mockImplementationOnce(unavailable);
  const { frames, complete } = fixture(
    "ready",
    undefined,
    undefined,
    undefined,
    progress,
  );
  const pending = saveStudyExport(
    studyId,
    job,
    new AbortController().signal,
    vi.fn(),
  );
  await vi.advanceTimersByTimeAsync(750);
  await expect(pending).resolves.toBe("requested");
  complete();
  await vi.advanceTimersByTimeAsync(750);
  expect(progress).toHaveBeenCalledTimes(2);
  expect(frames.size).toBe(1);
  await vi.advanceTimersByTimeAsync(10_000);
  expect(frames.size).toBe(0);
});

it("keeps a released target when its initiating session ends before completion is known", async () => {
  const { frame, fetchMock } = fixture();
  const pending = saveStudyExport(
    studyId,
    job,
    new AbortController().signal,
    vi.fn(),
  );
  await vi.advanceTimersByTimeAsync(750);
  await expect(pending).resolves.toBe("requested");
  setAccessTokenProvider(() => Promise.resolve("replacement"));
  await vi.advanceTimersByTimeAsync(1500);
  expect(frame.remove).not.toHaveBeenCalled();
  expect(fetchMock).toHaveBeenCalledTimes(3);
});
