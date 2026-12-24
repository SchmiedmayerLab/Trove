//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { Button, DataTable } from "@schmiedmayerlab/grove-design-system";
import { useQuery } from "@tanstack/react-query";
import { createColumnHelper } from "@tanstack/react-table";
import { useState } from "react";
import { Card } from "@/components/ui/Card";
import { getStudyParticipantStatusOptions } from "@/lib/api/generated/@tanstack/react-query.gen";
import type {
  StudyParticipantCollectionStatus,
  StudyParticipantStatus,
  StudyParticipantTaskStatus,
} from "@/lib/api/generated/types.gen";
import { ParticipantsLoadFailure } from "./ParticipantsLoadFailure";

const dateTime = (value: Date | string) =>
  new Intl.DateTimeFormat(undefined, {
    dateStyle: "medium",
    timeStyle: "short",
  }).format(new Date(value));

const count = (value: number) => value.toLocaleString();

const states: Record<StudyParticipantStatus["state"], string> = {
  awaitingConsent: "Awaiting consent",
  active: "Active",
  ended: "Ended",
  withdrawn: "Withdrawn",
};

const collectionStates: Record<
  StudyParticipantCollectionStatus["state"],
  string
> = {
  notExpected: "Not expected",
  noDataYet: "No data yet",
  delayed: "Delayed",
  knownFailure: "Known failure",
  delivered: "Delivered",
  unknown: "Unknown",
};

const collectionFailures: Record<
  NonNullable<StudyParticipantCollectionStatus["failure"]>,
  string
> = {
  sourceRevoked: "app source revoked",
  providerDisconnected: "provider disconnected",
  reauthorizationRequired: "provider needs reauthorization",
  providerError: "provider error",
  recordsRefused: "records refused",
};

const historyLabels: Record<
  NonNullable<StudyParticipantCollectionStatus["history"]>,
  string
> = {
  loading: "Earlier provider data is loading",
  complete: "Earlier provider data is complete",
  failing: "Earlier provider data could not be loaded, retrying",
};

const adherence = (tasks: StudyParticipantTaskStatus) =>
  `${count(tasks.completedDue)} of ${count(tasks.due)} due`;

const column = createColumnHelper<StudyParticipantStatus>();

const columns = [
  column.accessor("enrollmentId", {
    header: "Enrollment",
    cell: ({ getValue }) => (
      <span className="font-mono text-xs">{getValue()}</span>
    ),
  }),
  column.accessor("state", {
    header: "Status",
    cell: ({ getValue }) => states[getValue()],
  }),
  column.accessor("currentRevision", {
    header: "Revision",
    cell: ({ getValue, row }) => {
      const latest = row.original.latestPublishedRevision;
      return getValue() === latest ?
          `v${latest}`
        : `v${getValue()} of v${latest}`;
    },
  }),
  column.accessor("tasks", {
    header: "Completed tasks",
    cell: ({ getValue }) => {
      const tasks = getValue();
      return tasks ? adherence(tasks) : "Not available";
    },
  }),
];

const TaskDetails = ({ tasks }: { tasks: StudyParticipantTaskStatus }) => (
  <div className="grid gap-1 text-sm">
    <p>
      Completed {count(tasks.completedDue)} of {count(tasks.due)} due tasks.{" "}
      {count(tasks.missed)} missed, {count(tasks.failed)} failed and{" "}
      {count(tasks.open)} open tasks count as due.
    </p>
    <p>
      {count(tasks.completedOnTime)} completed on time,{" "}
      {count(tasks.completedLate)} late. {count(tasks.upcoming)} upcoming,{" "}
      {count(tasks.excused)} excused and {count(tasks.cancelled)} cancelled
      tasks are not due.
    </p>
    <p className="text-text-secondary">
      Calculated through {dateTime(tasks.computedThrough)} at task stream
      version {count(tasks.watermark)}.
      {tasks.assignedThrough &&
        ` Tasks are assigned through ${dateTime(tasks.assignedThrough)}; later work is not counted yet.`}
    </p>
  </div>
);

const CollectionWindow = ({
  item,
  position,
}: {
  item: StudyParticipantCollectionStatus;
  position: number;
}) => (
  <li className="grid gap-1 py-3 text-sm">
    <div className="wrap-anywhere">
      <span className="font-medium">Requirement {count(position + 1)} </span>
      <bdi>{item.profile}</bdi>
      {item.sourceTypeIdentifier && (
        <>
          {" "}
          (<bdi>{item.sourceTypeIdentifier}</bdi>)
        </>
      )}
    </div>
    <span>
      {item.sourceKind === "server-worker" ? "Provider" : "Participant app"},{" "}
      {item.requirement}: {collectionStates[item.state]}
      {item.failure && `, ${collectionFailures[item.failure]}`}
    </span>
    <span>
      Expected from {dateTime(item.expectedFrom)}
      {item.expectedUntil && ` until ${dateTime(item.expectedUntil)}`}
    </span>
    {item.lastDeliveryAt && (
      <span>Last delivery {dateTime(item.lastDeliveryAt)}</span>
    )}
    {item.acceptedThrough && (
      <span>
        Provider data accepted through {dateTime(item.acceptedThrough)}
      </span>
    )}
    {item.history && <span>{historyLabels[item.history]}</span>}
    {item.refusedRecords > 0 && (
      <span>
        {count(item.refusedRecords)}{" "}
        {item.refusedRecords === 1 ? "record" : "records"} refused
      </span>
    )}
  </li>
);

const EnrollmentDetails = ({
  participant,
}: {
  participant: StudyParticipantStatus;
}) => {
  const { tasks, collection } = participant;
  return (
    <Card className="grid gap-4 p-4">
      <h2 className="font-medium">
        Enrollment <span className="font-mono">{participant.enrollmentId}</span>
      </h2>
      {participant.consent && (
        <p className="text-sm">
          Consent accepted {dateTime(participant.consent.acceptedAt)}
        </p>
      )}
      {tasks && <TaskDetails tasks={tasks} />}
      <h3 className="font-medium">Collection</h3>
      {collection?.length ?
        <ul className="divide-border-tertiary divide-y">
          {collection.map((item, position) => (
            <CollectionWindow
              // eslint-disable-next-line @eslint-react/no-array-index-key -- the publication's requirement position identifies the window
              key={`${participant.enrollmentId}:${participant.currentRevision}:${position}`}
              item={item}
              position={position}
            />
          ))}
        </ul>
      : <p className="text-sm">
          {collection ?
            "No collection requirements."
          : "No collection status for this enrollment."}
        </p>
      }
      <p className="text-text-secondary text-sm">
        Collection states describe what reached the study. Missing data does not
        show that the participant did not collect it.
      </p>
    </Card>
  );
};

/** Each page request is an audited disclosure, so the route renders this panel only on request. */
export const ParticipantStatusPanel = ({ studyId }: { studyId: string }) => {
  const [cursors, setCursors] = useState<string[]>([]);
  const [selected, setSelected] = useState<string>();
  const { data, isFetching, error, refetch } = useQuery({
    ...getStudyParticipantStatusOptions({
      path: { studyId },
      query: { after: cursors.at(-1), limit: 10 },
    }),
    gcTime: 0,
    retry: false,
    refetchOnWindowFocus: false,
  });
  const page =
    data?.studyId.toLowerCase() === studyId.toLowerCase() ? data : undefined;
  const participant = page?.items.find(
    (item) => item.enrollmentId === selected,
  );
  if (error || (data && !page)) {
    return (
      <ParticipantsLoadFailure
        subject="Participant status"
        error={error}
        onRetry={() => {
          void refetch();
        }}
      />
    );
  }
  return (
    <>
      <Card className="overflow-hidden">
        <DataTable
          loading={isFetching}
          entityName="enrollments"
          columns={columns}
          data={page?.items ?? []}
          bordered={false}
        />
        {page && (
          <div className="flex flex-wrap items-center justify-between gap-3 p-4">
            <label className="flex flex-wrap items-center gap-2 text-sm">
              Enrollment details
              <select
                className="border-border-tertiary bg-layer max-w-full rounded-md border p-1"
                value={selected ?? ""}
                onChange={(event) => {
                  setSelected(event.target.value || undefined);
                }}
              >
                <option value="">Select an enrollment</option>
                {page.items.map(({ enrollmentId }) => (
                  <option key={enrollmentId} value={enrollmentId}>
                    {enrollmentId}
                  </option>
                ))}
              </select>
            </label>
            <div className="flex gap-2">
              <Button
                type="button"
                size="xs"
                variant="outlineBg"
                disabled={isFetching || !cursors.length}
                onClick={() => {
                  setSelected(undefined);
                  setCursors(cursors.slice(0, -1));
                }}
              >
                Previous page
              </Button>
              <Button
                type="button"
                size="xs"
                variant="outlineBg"
                disabled={isFetching || !page.nextAfter}
                onClick={() => {
                  if (!page.nextAfter) return;
                  setSelected(undefined);
                  setCursors([...cursors, page.nextAfter]);
                }}
              >
                Next page
              </Button>
            </div>
            <p className="text-text-secondary w-full text-sm">
              Calculated {dateTime(page.computedAt)}
            </p>
          </div>
        )}
      </Card>
      {participant && <EnrollmentDetails participant={participant} />}
    </>
  );
};
