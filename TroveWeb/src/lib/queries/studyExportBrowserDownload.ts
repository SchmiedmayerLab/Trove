// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { ApiError, apiSessionSignal, client } from "@/lib/api/client";
import {
  createStudyExportBrowserDownload,
  getStudyExportBrowserDownload,
  releaseStudyExportBrowserDownload,
} from "@/lib/api/generated/sdk.gen";
import type {
  CancelStudyExportBrowserDownloadData,
  RedeemStudyExportBrowserDownloadData,
} from "@/lib/api/generated/types.gen";
import {
  zStudyExportBrowserGrant,
  zStudyExportBrowserProgress,
} from "@/lib/api/generated/zod.gen";

const attachment: RedeemStudyExportBrowserDownloadData["url"] =
  "/studies/{studyId}/exports/{exportId}/browser-downloads/attachment";
const cancellation: CancelStudyExportBrowserDownloadData["url"] =
  "/studies/{studyId}/exports/{exportId}/browser-downloads/cancel";

const submitAttachment = (url: string, id: string, capability: string) => {
  const frame = document.createElement("iframe");
  frame.hidden = true;
  frame.name = `study-export-${id}`;
  const form = document.createElement("form");
  form.hidden = true;
  form.action = url;
  form.method = "post";
  form.target = frame.name;
  const input = document.createElement("input");
  input.type = "hidden";
  input.name = "capability";
  input.value = capability;
  form.append(input);
  document.body.append(frame, form);
  try {
    form.submit();
  } catch (error) {
    frame.remove();
    throw error;
  } finally {
    form.remove();
  }
  return frame;
};

/**
 * A request is refused with 503 while the server cannot authorize it, for example because another
 * export of the study is published. Repeating a release for about 15 minutes covers a long publication.
 */
const busyPause = 10_000;
const maximumBusyAnswers = 60;

/**
 * The server asks the identity provider for the session and the access on every progress request. The
 * first request follows soon, so that a small archive is released without a long wait.
 */
const firstProgressPause = 750;
const progressPause = 5_000;

const pollInterval = (signal: AbortSignal, pause: number) =>
  new Promise<void>((resolve, reject) => {
    signal.throwIfAborted();
    const abort = () => {
      clearTimeout(timer);
      reject(
        signal.reason instanceof Error ?
          signal.reason
        : new DOMException("Download cancelled", "AbortError"),
      );
    };
    const timer = setTimeout(() => {
      signal.removeEventListener("abort", abort);
      resolve();
    }, pause);
    signal.addEventListener("abort", abort, { once: true });
  });

/** The server authorizes every attempt completely and keeps the transfer between them. */
const repeatWhileBusy = async <Result>(
  request: () => Promise<Result>,
  signal: AbortSignal,
): Promise<Result> => {
  for (let refusals = 0; ;) {
    try {
      return await request();
    } catch (problem) {
      refusals += 1;
      if (
        !(problem instanceof ApiError && problem.status === 503) ||
        refusals > maximumBusyAnswers
      )
        throw problem;
    }
    await pollInterval(signal, busyPause);
  }
};

const removeCompletedAttachment = async (
  frame: HTMLIFrameElement,
  path: { studyId: string; exportId: string; downloadId: string },
  byteCount: bigint,
  session: AbortSignal,
) => {
  // Release acknowledges authorization. The server records the full count
  // after writing the tail. Wait for that signal before removing the target.
  const signal = AbortSignal.any([session, AbortSignal.timeout(120_000)]);
  for (let pause = firstProgressPause; ; pause = progressPause) {
    await pollInterval(signal, pause);
    const { data } = await repeatWhileBusy(
      () =>
        getStudyExportBrowserDownload({
          path,
          signal,
          cache: "no-store",
          throwOnError: true,
        }),
      signal,
    );
    signal.throwIfAborted();
    const progress = zStudyExportBrowserProgress.parse(data);
    if (progress.state !== "released") return;
    const sent = BigInt(progress.bytesSent);
    if (sent === byteCount) frame.remove();
    if (sent >= byteCount) return;
  }
};

export const requestBrowserArchive = async (
  path: { studyId: string; exportId: string },
  archive: { byteCount: string; sha256: string },
  signal: AbortSignal,
  report: (bytes: bigint) => void,
  finalizing: () => void,
): Promise<"requested"> => {
  const session = apiSessionSignal();
  const byteCount = BigInt(archive.byteCount);
  const options = { signal, cache: "no-store", throwOnError: true } as const;
  const grant = zStudyExportBrowserGrant.parse(
    (
      await createStudyExportBrowserDownload({
        ...options,
        path,
        body: archive,
      })
    ).data,
  );
  const controlPath = { ...path, downloadId: grant.downloadId };
  const cancelUrl = client.buildUrl({ url: cancellation, path });
  let finished = false;
  let cancelSent = false;
  const cancel = () => {
    if (finished || cancelSent) return;
    cancelSent = true;
    // The original OAuth session may already be detached. The form capability
    // authorizes only cancellation of this exact attempt, even after redemption.
    void globalThis
      .fetch(cancelUrl, {
        method: "POST",
        body: new URLSearchParams({ capability: grant.capability }),
        credentials: "omit",
        redirect: "error",
        keepalive: true,
      })
      .catch(() => undefined);
  };
  signal.addEventListener("abort", cancel, { once: true });
  let frame: HTMLIFrameElement | undefined;
  let releaseStarted = false;
  try {
    signal.throwIfAborted();
    frame = submitAttachment(
      client.buildUrl({ url: attachment, path }),
      grant.downloadId,
      grant.capability,
    );
    for (let pause = firstProgressPause; ; pause = progressPause) {
      await pollInterval(signal, pause);
      const { data } = await repeatWhileBusy(
        () => getStudyExportBrowserDownload({ ...options, path: controlPath }),
        signal,
      );
      const progress = zStudyExportBrowserProgress.parse(data);
      signal.throwIfAborted();
      const sent = BigInt(progress.bytesSent);
      if (
        sent >= byteCount ||
        progress.state === "failed" ||
        progress.state === "released"
      )
        throw new Error("The archive transfer did not finish verification.");
      report(sent);
      if (progress.state === "ready") break;
    }
    finalizing();
    signal.throwIfAborted();
    releaseStarted = true;
    await repeatWhileBusy(
      () =>
        releaseStudyExportBrowserDownload({ ...options, path: controlPath }),
      signal,
    );
    // Cleanup only uses the initiating API session and never cancels the transfer.
    finished = true;
    void removeCompletedAttachment(
      frame,
      controlPath,
      byteCount,
      session,
    ).catch(() => undefined);
    signal.throwIfAborted();
    return "requested";
  } finally {
    signal.removeEventListener("abort", cancel);
    cancel();
    // After sending a release, the server may have accepted it even if fetch
    // was interrupted. Keep that native transfer independent of page cleanup.
    if (!releaseStarted) frame?.remove();
  }
};
