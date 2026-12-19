// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { useQuery } from "@tanstack/react-query";
import type { GroupResponse, StudyGrant } from "@/lib/api/generated/types.gen";
import { groupRetrieveQueryOptions } from "@/lib/queries/group";
import { studyListQueryOptions } from "@/lib/queries/study";

const editingGrants = new Set<StudyGrant>([
  "study-editor",
  "principal-investigator",
]);

/**
 * Whether the caller edits the study: an administrator of the study's team, or a holder of the study-editor or
 * principal-investigator grant. The server decides; the dashboard only hides controls it would refuse.
 */
export const canEditStudy = (
  group: Pick<GroupResponse, "id" | "role"> | undefined,
  study: { id: string; grants: StudyGrant[] } | undefined,
  groupId: string,
) =>
  group?.id === groupId &&
  study !== undefined &&
  (group.role === "admin" ||
    study.grants.some((grant) => editingGrants.has(grant)));

/** Edit access to the given study, or undefined while the team and its studies load. */
export const useStudyEditAccess = (groupId: string, studyId: string) => {
  const { data: group } = useQuery(groupRetrieveQueryOptions({ groupId }));
  const { data: studies } = useQuery(studyListQueryOptions({ groupId }));
  if (!group || !studies) return undefined;
  return canEditStudy(
    group,
    studies.find((study) => study.id === studyId),
    groupId,
  );
};

const dataGrants = new Set<StudyGrant>([
  "data-reader",
  "data-exporter",
  "principal-investigator",
]);

/** Whether the caller holds a grant that inspects the study's collected data. No team role implies one. */
export const canInspectStudyData = (
  study: { grants: StudyGrant[] } | undefined,
) => study?.grants.some((grant) => dataGrants.has(grant)) === true;

/** Data access to the given study, or undefined while its team's studies load. */
export const useStudyDataAccess = (groupId: string, studyId: string) => {
  const { data: studies } = useQuery(studyListQueryOptions({ groupId }));
  if (!studies) return undefined;
  return canInspectStudyData(studies.find((study) => study.id === studyId));
};
