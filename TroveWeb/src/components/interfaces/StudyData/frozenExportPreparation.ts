// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { ApiError } from "@/lib/api/client";
import {
  executeStudyExport,
  getStudyExport,
} from "@/lib/api/generated/sdk.gen";
import type { ExportManifest } from "@/lib/api/studyExportTransport";
import { confirmExportCapture } from "./frozenExportScope";

const pollInterval = 10_000;

/**
 * A status request is refused with 503 when the server has no free connection, cannot reach the
 * identity provider, or cannot lock the records of an export that has just finished.
 */
const maximumBusyPolls = 90;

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

/**
 * How a failed request that was not a download affects the displayed manifest. A manifest stays
 * when the failure says nothing about it, because preparation continues on the server.
 */
export const exportRequestFailure = (
  problem: unknown,
): { keepsManifest: boolean; message: string } => {
  if (problem instanceof ApiError) {
    switch (problem.status) {
      case 401:
        return {
          keepsManifest: false,
          message: "Your session is no longer authorized. Sign in again.",
        };
      case 403:
        return {
          keepsManifest: false,
          message:
            "You do not have permission to read this export. Contact your group administrator.",
        };
      case 404:
        return {
          keepsManifest: false,
          message: "The server found no such export or study.",
        };
      case 429:
        return {
          keepsManifest: true,
          message:
            "Too many requests. Wait a minute, then read the manifest again.",
        };
      case 503:
        return {
          keepsManifest: true,
          message:
            "Exports are temporarily unavailable. Read the manifest again in a moment.",
        };
      default:
        return {
          keepsManifest: true,
          message:
            problem.status < 500 ?
              "The server refused the export request. Check the selection and the identifier."
            : "The export request failed. Read the manifest again.",
        };
    }
  }
  // Fetch reports an unreachable server as a TypeError. Any other error is an unusable manifest.
  return problem instanceof TypeError ?
      {
        keepsManifest: true,
        message:
          "The server could not be reached. Check your connection, then read the manifest again.",
      }
    : {
        keepsManifest: false,
        message: "The server returned an unexpected export manifest.",
      };
};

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
  let busyPolls = 0;
  while (isPreparingExport(next)) {
    await waitForPoll(signal);
    signal.throwIfAborted();
    let data: unknown;
    try {
      ({ data } = await getStudyExport(options));
    } catch (problem) {
      busyPolls += 1;
      if (
        !(problem instanceof ApiError && problem.status === 503) ||
        busyPolls > maximumBusyPolls
      )
        throw problem;
      continue;
    }
    busyPolls = 0;
    next = accept(data);
  }
};
