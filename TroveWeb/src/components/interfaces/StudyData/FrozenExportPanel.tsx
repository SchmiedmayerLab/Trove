// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { Button } from "@schmiedmayerlab/grove-design-system";
import { type ReactNode, useEffect, useRef, useState } from "react";
import { Card } from "@/components/ui/Card";
import { apiSessionSignal } from "@/lib/api/client";
import { createStudyExport, getStudyExport } from "@/lib/api/generated/sdk.gen";
import type {
  FrozenExportRequest,
  FrozenExportScope,
} from "@/lib/api/generated/types.gen";
import type { ExportManifest } from "@/lib/api/studyExportTransport";
import { saveStudyExport } from "@/lib/queries/studyExportDownload";
import {
  exportRequestFailure,
  followExportPreparation,
  isPreparingExport,
} from "./frozenExportPreparation";
import {
  confirmExportCapture,
  exportCaptureRequest,
  fullExportScope,
  parseExportManifest,
} from "./frozenExportScope";
import { FrozenExportScopeForm } from "./FrozenExportScopeForm";

const CapturedScope = ({
  scope = fullExportScope,
}: {
  scope?: FrozenExportScope;
}) => {
  const { measurementTypes, subjectIds } = scope;
  let measurements: ReactNode =
    scope.allMeasurements ? "All eligible types" : "None";
  let subjects: ReactNode =
    subjectIds === undefined ? "All eligible participants" : "None";
  if (!scope.allMeasurements && measurementTypes?.length) {
    measurements = (
      <details>
        <summary>{measurementTypes.length.toLocaleString()} selected</summary>
        <ul className="list-inside list-disc wrap-anywhere">
          {measurementTypes.map(({ profile, sourceTypeIdentifier }) => (
            <li key={JSON.stringify([profile, sourceTypeIdentifier])}>
              <bdi>{profile}</bdi> (
              {sourceTypeIdentifier ?
                <bdi className="whitespace-pre-wrap">
                  {sourceTypeIdentifier}
                </bdi>
              : "all sources"}
              )
            </li>
          ))}
        </ul>
      </details>
    );
  }
  if (subjectIds?.length) {
    subjects = (
      <details>
        <summary>{subjectIds.length.toLocaleString()} selected</summary>
        <ul className="list-inside list-disc wrap-anywhere">
          {subjectIds.map((id) => (
            <li key={id}>
              <bdi>{id}</bdi>
            </li>
          ))}
        </ul>
      </details>
    );
  }
  return (
    <section className="my-3">
      <h3 className="font-medium">Captured scope</h3>
      <dl className="grid gap-x-4 gap-y-2 sm:grid-cols-[auto_1fr]">
        <dt>Tasks and questionnaire responses</dt>
        <dd>{scope.tasksAndQuestionnaires ? "Included" : "Excluded"}</dd>
        <dt>Clinical documents</dt>
        <dd>{scope.clinicalDocuments ? "Included" : "Excluded"}</dd>
        <dt>Measurements</dt>
        <dd className="min-w-0">{measurements}</dd>
        <dt>Start (inclusive)</dt>
        <dd>
          {scope.start ?
            <time dateTime={scope.start} dir="ltr">
              {scope.start}
            </time>
          : "Unbounded"}
        </dd>
        <dt>End (exclusive)</dt>
        <dd>
          {scope.end ?
            <time dateTime={scope.end} dir="ltr">
              {scope.end}
            </time>
          : "Unbounded"}
        </dd>
        <dt>Study subjects</dt>
        <dd className="min-w-0">{subjects}</dd>
      </dl>
    </section>
  );
};

type DownloadStatus =
  | { state: "receiving"; percent: number }
  | { state: "finalizing" | "saved" | "requested" | "cancelled" };

const preparationMessage = {
  awaiting: "Ready to prepare.",
  queued: "Preparation queued.",
  preparing: "Preparing archive…",
  blocked:
    "Preparation blocked. Ask a study administrator to check requester access and member eligibility. The original requester can retry after the issue is resolved.",
};

const downloadMessage = {
  finalizing: "Finalizing verified archive…",
  saved: "Archive saved.",
  requested: "Archive released to your browser.",
  cancelled: "Download cancellation requested.",
};

export const FrozenExportPanel = ({ studyId }: { studyId: string }) => {
  const [job, setJob] = useState<ExportManifest>();
  const [exportId, setExportId] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [download, setDownload] = useState<DownloadStatus>();
  const pendingRef = useRef<AbortController | undefined>(undefined);
  const requestRef = useRef<FrozenExportRequest | undefined>(undefined);
  useEffect(() => () => pendingRef.current?.abort(), []);

  const updateManifest = async (
    action: FrozenExportRequest | "read",
    signal: AbortSignal,
  ) => {
    const options = {
      signal,
      cache: "no-store",
      parseAs: "text",
      throwOnError: true,
    } as const;
    const path = { studyId, exportId };
    let result;
    const isCapture = typeof action !== "string";
    if (isCapture) {
      result = await createStudyExport({
        ...options,
        path: { studyId },
        body: action,
      });
    } else {
      result = await getStudyExport({ ...options, path });
    }
    signal.throwIfAborted();
    const next =
      isCapture ?
        confirmExportCapture(result.data, action)
      : parseExportManifest(result.data);
    if (
      next.studyId.toLowerCase() !== studyId.toLowerCase() ||
      (!isCapture && next.id.toLowerCase() !== exportId.toLowerCase())
    )
      throw new Error();
    setJob(next);
    setExportId(next.id);
    if (isCapture) requestRef.current = undefined;
    return next;
  };

  const downloadArchive = async (signal: AbortSignal) => {
    if (job?.status !== "ready") return;
    setDownload({ state: "receiving", percent: 0 });
    const state = await saveStudyExport(
      studyId,
      job,
      signal,
      (received) => {
        if (job.byteCount)
          setDownload({
            state: "receiving",
            percent: Number((received * 100n) / BigInt(job.byteCount)),
          });
      },
      () => setDownload({ state: "finalizing" }),
    );
    setDownload({ state });
  };

  const run = async (
    action: FrozenExportRequest | "read" | "execute" | "download",
  ) => {
    if (pendingRef.current) return;
    const controller = new AbortController();
    pendingRef.current = controller;
    const session = apiSessionSignal();
    const signal = AbortSignal.any([controller.signal, session]);
    setBusy(true);
    setError("");
    setDownload(undefined);
    try {
      if (action === "download") {
        await downloadArchive(signal);
        return;
      }
      const captured =
        action === "execute" ? job : await updateManifest(action, signal);
      if (captured && (action === "execute" || isPreparingExport(captured))) {
        await followExportPreparation(
          captured,
          action === "execute",
          signal,
          setJob,
        );
      }
    } catch (problem) {
      if (
        signal.aborted ||
        (problem instanceof DOMException && problem.name === "AbortError")
      ) {
        if (session.aborted) {
          setJob(undefined);
          setExportId("");
          requestRef.current = undefined;
          setDownload(undefined);
        } else if (action === "download") setDownload({ state: "cancelled" });
        return;
      }
      if (action === "download") {
        setDownload(undefined);
        setError(
          "Unable to save the verified archive. Check your access and available disk space.",
        );
      } else {
        const failure = exportRequestFailure(problem);
        if (!failure.keepsManifest) setJob(undefined);
        setError(failure.message);
      }
    } finally {
      pendingRef.current = undefined;
      setBusy(false);
    }
  };

  return (
    <Card className="gap-3 p-5">
      <h2 className="text-lg font-medium">Frozen study exports</h2>
      <FrozenExportScopeForm
        busy={busy}
        onCapture={(versions, scope) => {
          if (pendingRef.current) return;
          const request = exportCaptureRequest(
            requestRef.current,
            versions,
            scope,
          );
          requestRef.current = request;
          void run(request);
        }}
      />
      <label>
        Export ID{" "}
        <input
          value={exportId}
          disabled={busy}
          onChange={(event) => {
            setExportId(event.target.value);
            setJob(undefined);
          }}
        />
      </label>
      <Button disabled={busy || !exportId} onClick={() => void run("read")}>
        Read manifest
      </Button>
      {job && (
        <div>
          <p role="status">
            {job.status === "ready" ?
              `Ready. Outputs: ${job.outputCount.toLocaleString()}.`
            : preparationMessage[job.preparation ?? "awaiting"]}
          </p>
          <CapturedScope scope={job.scope} />
          {job.status === "queued" ?
            <>
              {!isPreparingExport(job) && (
                <Button disabled={busy} onClick={() => void run("execute")}>
                  {job.preparation === "blocked" ?
                    "Retry preparation"
                  : "Prepare file"}
                </Button>
              )}
            </>
          : <>
              <p>
                SHA-256 <code>{job.sha256}</code>
              </p>
              <Button disabled={busy} onClick={() => void run("download")}>
                Download archive
              </Button>
              {download?.state === "receiving" ?
                <label>
                  Downloading archive{" "}
                  <progress max={100} value={download.percent} />
                </label>
              : download && (
                  <p role="status">{downloadMessage[download.state]}</p>
                )
              }
              {(download?.state === "receiving" ||
                download?.state === "finalizing") && (
                <Button onClick={() => pendingRef.current?.abort()}>
                  Cancel download
                </Button>
              )}
            </>
          }
          <details>
            <summary>Manifest</summary>
            <pre className="overflow-auto">
              {JSON.stringify(
                job,
                (_, value: unknown) =>
                  typeof value === "bigint" ? value.toString() : value,
                2,
              )}
            </pre>
          </details>
        </div>
      )}
      {error && <p role="alert">{error}</p>}
    </Card>
  );
};
