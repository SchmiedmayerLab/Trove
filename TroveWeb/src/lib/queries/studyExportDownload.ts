// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { sha256 } from "@noble/hashes/sha2.js";
import { bytesToHex } from "@noble/hashes/utils.js";
import { apiSessionSignal } from "@/lib/api/client";
import { downloadStudyExport } from "@/lib/api/generated/sdk.gen";
import {
  type ExportManifest,
  validateStudyExportIds,
} from "@/lib/api/studyExportTransport";
import { browserSavePicker } from "./browserSavePicker";
import { requestBrowserArchive } from "./studyExportBrowserDownload";

const archiveMediaType = "application/octet-stream";
const mismatch = () =>
  new Error("The export file does not match its manifest.");

/** Extend verification across stream chunks and close the destination only on a match. */
const verifyArchiveStream = (
  byteCount: bigint,
  checksum: string,
  signal: AbortSignal,
  onProgress: (received: bigint) => void,
): TransformStream<Uint8Array<ArrayBuffer>, Uint8Array<ArrayBuffer>> => {
  let received = 0n;
  const digest = sha256.create();
  return new TransformStream({
    transform(chunk, controller) {
      signal.throwIfAborted();
      if (BigInt(chunk.byteLength) > byteCount - received) throw mismatch();
      digest.update(chunk);
      received += BigInt(chunk.byteLength);
      controller.enqueue(chunk);
      onProgress(received);
    },
    flush() {
      signal.throwIfAborted();
      if (received !== byteCount || bytesToHex(digest.digest()) !== checksum)
        throw mismatch();
    },
  });
};

export const saveStudyExport = async (
  studyId: string,
  job: ExportManifest,
  cancellation: AbortSignal,
  progress: (received: bigint) => void,
  onFinalizing: () => void = () => undefined,
): Promise<"saved" | "requested"> => {
  validateStudyExportIds(studyId, job.id);
  const { byteCount, sha256: checksum } = job;
  if (
    job.status !== "ready" ||
    job.studyId.toLowerCase() !== studyId.toLowerCase() ||
    byteCount === undefined ||
    (typeof byteCount !== "bigint" && !Number.isSafeInteger(byteCount)) ||
    byteCount <= 0 ||
    !checksum ||
    !/^[a-f0-9]{64}$/.test(checksum)
  )
    throw mismatch();

  const signal = AbortSignal.any([cancellation, apiSessionSignal()]);
  signal.throwIfAborted();
  const picker = browserSavePicker();
  if (!picker)
    return requestBrowserArchive(
      { studyId, exportId: job.id },
      { byteCount: String(byteCount), sha256: checksum },
      signal,
      progress,
      onFinalizing,
    );
  const name = `study-export-${job.id}.tar`;
  // Acquire the file handle directly from the user gesture, before authentication awaits.
  const handle = await picker.call(window, {
    suggestedName: name,
    types: [
      {
        description: "Study export archive",
        accept: { [archiveMediaType]: [".tar"] },
      },
    ],
  });
  signal.throwIfAborted();
  const { response, request } = await downloadStudyExport({
    signal,
    cache: "no-store",
    throwOnError: true,
    path: { studyId, exportId: job.id },
    parseAs: "stream",
  });
  const active = AbortSignal.any([signal, request.signal]);
  const stream = response.body;
  let destination: WritableStream<Uint8Array<ArrayBuffer>> | undefined;
  let published = false;
  try {
    active.throwIfAborted();
    const encoding = response.headers.get("content-encoding");
    const length = response.headers.get("content-length");
    if (
      !stream ||
      response.headers.get("content-type")?.trim().toLowerCase() !==
        archiveMediaType ||
      response.headers.get("cache-control")?.trim().toLowerCase() !==
        "no-store" ||
      (encoding !== null && encoding.trim().toLowerCase() !== "identity") ||
      (length !== null && length !== String(byteCount))
    )
      throw mismatch();
    destination = await handle.createWritable();
    active.throwIfAborted();
    await stream
      .pipeThrough(
        verifyArchiveStream(BigInt(byteCount), checksum, active, progress),
      )
      .pipeTo(destination, { signal: active, preventClose: true });
    active.throwIfAborted();
    onFinalizing();
    active.throwIfAborted();
    await destination.close();
    published = true;
    return "saved";
  } finally {
    if (!published) {
      await stream?.cancel().catch(() => undefined);
      await destination?.abort().catch(() => undefined);
    }
  }
};
