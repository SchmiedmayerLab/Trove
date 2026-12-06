// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { z } from "zod";
import type { FrozenExport } from "./generated/types.gen";

/** The API encodes byteCount as a JSON integer, which can exceed Number precision. */
export type ExportManifest = Omit<FrozenExport, "byteCount"> & {
  byteCount?: number | bigint;
};

const studyExports = "/studies/{studyId}/exports";
const studyExport = `${studyExports}/{exportId}`;
const archiveDownload = `${studyExport}/download`;
const browserDownload = `${studyExport}/browser-downloads`;
const browserProgress = `${browserDownload}/{downloadId}`;
const browserRelease = `${browserProgress}/release`;
const recordPage = `${studyExport}/records`;
const closeSession = "/exports/browser-downloads/close-session";
const manifests = new Set([
  studyExports,
  studyExport,
  `${studyExport}/execution`,
  browserDownload,
  browserProgress,
  browserRelease,
]);

const manifestByteLimit = 1024 * 1024;
// Match StudyExportLimits.maximumPageBytes for every server configuration.
const pageByteLimit = 96 * 1024 * 1024;
const errorByteLimit = 64 * 1024;
const uuid = z.uuid();

export const validateStudyExportIds = (studyId: unknown, exportId: unknown) => {
  uuid.parse(studyId);
  uuid.parse(exportId);
};

const isStudyExportRoute = (route: string) =>
  manifests.has(route) || route === archiveDownload || route === recordPage;

export const validateStudyExportRoute = (
  route: string,
  path: Record<string, unknown> | undefined,
) => {
  if (route === studyExports) uuid.parse(path?.studyId);
  else if (isStudyExportRoute(route))
    validateStudyExportIds(path?.studyId, path?.exportId);
  if (route === browserProgress || route === browserRelease)
    uuid.parse(path?.downloadId);
};

/** Read at most the JSON byte budget before the generated client can decode it. */
export const boundStudyExportResponse = async (
  route: string,
  response: Response,
  signal: AbortSignal,
): Promise<Response> => {
  if (!isStudyExportRoute(route) && route !== closeSession) return response;
  if (
    response.ok &&
    response.status !==
      (route === browserRelease || route === closeSession ? 204 : 200)
  ) {
    await response.body?.cancel().catch(() => undefined);
    throw new Error(`Unexpected export response status (${response.status}).`);
  }
  if (response.ok && route === archiveDownload) return response;
  // A browser can expose an empty stream on a 204. Pass the acknowledgement through.
  if (response.status === 204 || !response.body) return response;

  const successLimit = route === recordPage ? pageByteLimit : manifestByteLimit;
  const limit = response.ok ? successLimit : errorByteLimit;
  const tooLarge = () =>
    new Error("The export response exceeds its byte limit.");
  if (Number(response.headers.get("content-length")) > limit) {
    await response.body.cancel().catch(() => undefined);
    throw tooLarge();
  }

  let buffer = new Uint8Array(0);
  let received = 0;
  await response.body.pipeTo(
    new WritableStream<Uint8Array>({
      write(chunk) {
        if (chunk.byteLength > limit - received) throw tooLarge();
        const end = received + chunk.byteLength;
        if (end > buffer.byteLength) {
          const expanded = new Uint8Array(
            Math.min(limit, Math.max(end, buffer.byteLength * 2)),
          );
          expanded.set(buffer);
          buffer = expanded;
        }
        buffer.set(chunk, received);
        received = end;
      },
    }),
    { signal },
  );
  signal.throwIfAborted();
  return new Response(buffer.subarray(0, received), {
    status: response.status,
    statusText: response.statusText,
    headers: response.headers,
  });
};
