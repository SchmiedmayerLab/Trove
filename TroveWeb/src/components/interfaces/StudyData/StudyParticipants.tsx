// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { Button, DataTable } from "@schmiedmayerlab/grove-design-system";
import { useQuery } from "@tanstack/react-query";
import { createColumnHelper } from "@tanstack/react-table";
import { type ReactNode, useState } from "react";
import { ParticipantStatusPanel } from "@/components/interfaces/StudyData/ParticipantStatusPanel";
import { Card } from "@/components/ui/Card";
import { RouteHeader } from "@/components/ui/RouteHeader";
import type { EnrollmentResponse } from "@/lib/api/generated/types.gen";
import { enrollmentListQueryOptions } from "@/lib/queries/enrollment";
import { useStudyDataAccess } from "@/lib/studyEditAccess";
import { cn } from "@/utils/cn";

const formatDateTime = (value?: string) => {
  if (!value) return "Not recorded";
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return value;
  return date.toLocaleString();
};

const columnHelper = createColumnHelper<EnrollmentResponse>();

const columns = [
  columnHelper.accessor("participantId", {
    id: "participantId",
    header: "Participant",
    cell: (cellContext) => (
      <span className="font-mono text-xs">{cellContext.getValue()}</span>
    ),
  }),
  columnHelper.accessor("currentRevision", {
    id: "currentRevision",
    header: "Revision",
    cell: (cellContext) => (
      <span className="tabular-nums">v{cellContext.getValue()}</span>
    ),
    maxSize: 100,
  }),
  columnHelper.accessor("enrolledAt", {
    id: "enrolledAt",
    header: "Enrolled",
    cell: (cellContext) => (
      <span className="text-text-secondary text-sm">
        {formatDateTime(cellContext.getValue())}
      </span>
    ),
  }),
  columnHelper.accessor("withdrawnAt", {
    id: "status",
    header: "Status",
    cell: (cellContext) => {
      const value = cellContext.getValue();
      return value ?
          <span className="text-text-tertiary text-sm">
            Withdrawn {formatDateTime(value)}
          </span>
        : <span className="text-text text-sm">Active</span>;
    },
  }),
  columnHelper.accessor("id", {
    id: "id",
    header: "Enrollment ID",
    cell: (cellContext) => (
      <span className="text-text-tertiary font-mono text-xs">
        {cellContext.getValue()}
      </span>
    ),
  }),
];

/** The study's enrollments and participant status, for a caller with a data grant on the study. */
export const StudyParticipants = ({
  groupId,
  studyId,
}: {
  groupId: string;
  studyId: string;
}) => {
  const [showStatus, setShowStatus] = useState(false);
  // Enrollments and participant status are collected data and need a data grant on the study.
  const dataAccess = useStudyDataAccess(groupId, studyId);
  const {
    data: enrollments,
    isLoading,
    isError,
  } = useQuery({
    ...enrollmentListQueryOptions({ studyId: studyId }),
    enabled: !showStatus && dataAccess === true,
  });

  const enrollmentList =
    isError ?
      <Card className="p-4">
        <p role="alert">Enrollments could not be loaded.</p>
      </Card>
    : <Card className="overflow-hidden">
        <DataTable
          // The grants decide whether the list is read; until they load, it is loading.
          loading={isLoading || dataAccess === undefined}
          entityName="enrollments"
          columns={columns}
          data={enrollments ?? []}
          bordered={false}
          className={cn(
            "!bg-layer",
            "[&_th]:bg-fill-secondary",
            "[&_th:last-of-type_button]:!hidden",
          )}
        />
      </Card>;

  let content: ReactNode = enrollmentList;
  if (dataAccess === false) {
    content = (
      <Card className="p-4">
        <p role="status">
          Participants are collected data. Reading them needs the data-reader,
          data-exporter or principal-investigator grant on the study.
        </p>
      </Card>
    );
  } else if (showStatus) {
    content = <ParticipantStatusPanel key={studyId} studyId={studyId} />;
  }

  return (
    <div>
      <RouteHeader
        title="Participants"
        description="Everyone enrolled in this study, including past withdrawals."
      />
      <div className="flex max-w-7xl flex-col gap-6 p-6 pb-12">
        <div className="flex flex-wrap gap-2">
          <Button
            type="button"
            size="xs"
            variant="outlineBg"
            aria-pressed={!showStatus}
            onClick={() => {
              setShowStatus(false);
            }}
          >
            Enrollments
          </Button>
          <Button
            type="button"
            size="xs"
            variant="outlineBg"
            aria-pressed={showStatus}
            // Participant status is collected data; it opens once a data grant is known.
            disabled={dataAccess !== true}
            onClick={() => {
              setShowStatus(true);
            }}
          >
            Participant status
          </Button>
        </div>
        {content}
      </div>
    </div>
  );
};
