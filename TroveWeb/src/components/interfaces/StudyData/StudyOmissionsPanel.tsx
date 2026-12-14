// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { Button } from "@schmiedmayerlab/grove-design-system";
import { useEffect, useRef, useState } from "react";
import { Card } from "@/components/ui/Card";
import type { StudyOmissionPage } from "@/lib/api/generated/types.gen";
import {
  loadStudyOmissions,
  omissionKindLabel,
  streamLabel,
  studyOmissionsErrorMessage,
} from "@/lib/queries/studyOmissions";

const pageSize = 50;

const formatInstant = (value: Date | string) =>
  new Intl.DateTimeFormat(undefined, {
    dateStyle: "medium",
    timeStyle: "medium",
  }).format(new Date(value));

const downloadPage = (page: StudyOmissionPage) => {
  const blob = new Blob([JSON.stringify(page, null, 2)], {
    type: "application/json",
  });
  const url = URL.createObjectURL(blob);
  const anchor = document.createElement("a");
  anchor.href = url;
  anchor.download = `study-omissions-${page.id}.json`;
  anchor.click();
  setTimeout(() => URL.revokeObjectURL(url), 0);
};

/** The route keys this component by study; AuthProvider unmounts it on session changes. */
export const StudyOmissionsPanel = ({ studyId }: { studyId: string }) => {
  const [page, setPage] = useState<StudyOmissionPage>();
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string>();
  const pendingRef = useRef<AbortController | null>(null);

  useEffect(() => () => pendingRef.current?.abort(), []);

  const load = async (before?: string) => {
    pendingRef.current?.abort();
    const controller = new AbortController();
    pendingRef.current = controller;
    setPage(undefined);
    setError(undefined);
    setLoading(true);
    try {
      const result = await loadStudyOmissions(
        studyId,
        pageSize,
        before,
        controller.signal,
      );
      if (!controller.signal.aborted) setPage(result);
    } catch (failure) {
      if (!controller.signal.aborted)
        setError(studyOmissionsErrorMessage(failure));
    } finally {
      if (!controller.signal.aborted) setLoading(false);
    }
  };

  return (
    <Card className="gap-5 p-5">
      <h2 className="text-lg font-medium">Omitted records</h2>
      <p className="text-text-secondary text-sm">
        Source records that collection skipped because they could not be
        converted, and records collected without some of their fields. Each
        entry names the record and the reason, never its values. Withdrawn
        participants are excluded.
      </p>
      <div className="flex flex-wrap items-end gap-4">
        <Button onClick={() => void load()} disabled={loading}>
          Load omitted records
        </Button>
        <Button
          onClick={() => void load(page?.nextBefore)}
          disabled={loading || !page?.nextBefore}
        >
          Older entries
        </Button>
        <Button
          onClick={() => page && downloadPage(page)}
          disabled={loading || !page}
        >
          Download JSON
        </Button>
      </div>
      {loading && <p role="status">Loading omitted records…</p>}
      {error && <p role="alert">{error}</p>}
      {page && (
        <>
          <p role="status">
            {page.total === 0 ?
              "No records were omitted from this study."
            : `Omitted records: ${page.total.toLocaleString()}.`}
          </p>
          {page.counts.length > 0 && (
            <div className="overflow-x-auto">
              <table className="w-full text-left text-sm">
                <caption className="sr-only">
                  Omitted records by stream and reason
                </caption>
                <thead>
                  <tr>
                    <th scope="col" className="p-2">
                      Stream
                    </th>
                    <th scope="col" className="p-2">
                      Kind
                    </th>
                    <th scope="col" className="p-2">
                      Reason
                    </th>
                    <th scope="col" className="p-2 text-end">
                      Records
                    </th>
                  </tr>
                </thead>
                <tbody>
                  {page.counts.map((count) => (
                    <tr
                      key={`${count.profile}|${count.sourceTypeIdentifier}|${count.kind}|${count.code}`}
                    >
                      <th
                        scope="row"
                        className="p-2 font-normal"
                        title={count.profile}
                      >
                        {streamLabel(count.profile, count.sourceTypeIdentifier)}
                      </th>
                      <td className="p-2">{omissionKindLabel(count.kind)}</td>
                      <td className="p-2">
                        <code>{count.code}</code>
                      </td>
                      <td className="p-2 text-end">
                        {count.count.toLocaleString()}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
          {page.omissions.length > 0 && (
            <div className="overflow-x-auto">
              <table className="w-full text-left text-sm">
                <caption className="sr-only">Omitted record entries</caption>
                <thead>
                  <tr>
                    <th scope="col" className="p-2">
                      Measured
                    </th>
                    <th scope="col" className="p-2">
                      Participant
                    </th>
                    <th scope="col" className="p-2">
                      Stream
                    </th>
                    <th scope="col" className="p-2">
                      Kind
                    </th>
                    <th scope="col" className="p-2">
                      Reasons
                    </th>
                    <th scope="col" className="p-2">
                      Source record
                    </th>
                  </tr>
                </thead>
                <tbody>
                  {page.omissions.map((omission) => (
                    <tr key={omission.omissionId}>
                      <th scope="row" className="p-2 font-normal">
                        {formatInstant(omission.record.effectiveStart)}
                      </th>
                      <td className="p-2">
                        <code>{omission.subject}</code>
                      </td>
                      <td className="p-2" title={omission.record.profile}>
                        {streamLabel(
                          omission.record.profile,
                          omission.record.sourceTypeIdentifier,
                        )}
                        {omission.origin === "provider-connection" &&
                          " from a provider connection"}
                      </td>
                      <td className="p-2">
                        {omissionKindLabel(omission.record.kind)}
                      </td>
                      <td className="p-2">
                        <ul>
                          {omission.record.reasons.map((reason) => (
                            <li key={`${reason.code}|${reason.location}`}>
                              <code>{reason.code}</code> at{" "}
                              <code>{reason.location}</code>
                            </li>
                          ))}
                        </ul>
                      </td>
                      <td
                        className="p-2 break-all"
                        title={omission.record.sourceRecord.system}
                      >
                        <code>{omission.record.sourceRecord.value}</code>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </>
      )}
    </Card>
  );
};
