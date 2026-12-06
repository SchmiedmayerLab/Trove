// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import {
  executeStudyExport,
  getStudyExport,
} from "@/lib/api/generated/sdk.gen";
import type { ExportManifest } from "@/lib/api/studyExportTransport";
import { confirmExportCapture } from "./frozenExportScope";

const pollInterval = 10_000;

const waitForPoll = (signal: AbortSignal) =>
  new Promise<void>((resolve, reject) => {
    signal.throwIfAborted();
    const onAbort = () => {
      clearTimeout(timer);
      reject(new DOMException("The request was cancelled.", "AbortError"));
    };
    const timer = setTimeout(() => {
      signal.removeEventListener("abort", onAbort);
      resolve();
    }, pollInterval);
    signal.addEventListener("abort", onAbort, { once: true });
  });

export const isPreparingExport = (job: ExportManifest) =>
  job.status === "queued" &&
  (job.preparation === "queued" || job.preparation === "preparing");

export const followExportPreparation = async (
  captured: ExportManifest,
  submit: boolean,
  signal: AbortSignal,
  onManifest: (job: ExportManifest) => void,
) => {
  const { versions, scope } = captured;
  const path = { studyId: captured.studyId, exportId: captured.id };
  const options = {
    path,
    signal,
    cache: "no-store",
    parseAs: "text",
    throwOnError: true,
  } as const;
  const accept = (data: unknown) => {
    signal.throwIfAborted();
    const next = confirmExportCapture(data, { versions, scope });
    if (
      next.studyId.toLowerCase() !== path.studyId.toLowerCase() ||
      next.id.toLowerCase() !== path.exportId.toLowerCase() ||
      (scope !== undefined && next.scope === undefined) ||
      (next.status === "queued" &&
        (next.preparation === undefined || next.preparation === "awaiting"))
    ) {
      throw new Error("The server returned an unexpected export manifest.");
    }
    onManifest(next);
    return next;
  };
  signal.throwIfAborted();
  let next = captured;
  if (submit) {
    next = accept(
      (
        await executeStudyExport({
          ...options,
          query: { background: true },
        })
      ).data,
    );
  }
  while (isPreparingExport(next)) {
    await waitForPoll(signal);
    signal.throwIfAborted();
    next = accept((await getStudyExport(options)).data);
  }
};
