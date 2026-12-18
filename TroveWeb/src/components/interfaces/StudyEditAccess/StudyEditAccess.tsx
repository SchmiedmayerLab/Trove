// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { useParams } from "@tanstack/react-router";
import type { ReactNode } from "react";
import { Card } from "@/components/ui/Card";
import { useStudyEditAccess } from "@/lib/studyEditAccess";

const RouteStudyEditAccess = ({
  groupId,
  studyId,
  children,
  denied,
}: {
  groupId: string;
  studyId: string;
  children: ReactNode;
  denied: ReactNode;
}) => {
  const access = useStudyEditAccess(groupId, studyId);
  if (access === undefined) return null;
  return access ? children : denied;
};

/** Renders its children only for a caller with edit access to the study of the current route. */
export const StudyEditOnly = ({
  children,
  denied = null,
}: {
  children: ReactNode;
  denied?: ReactNode;
}) => {
  const { group, study } = useParams({ strict: false });
  if (!group || !study) return null;
  return (
    <RouteStudyEditAccess groupId={group} studyId={study} denied={denied}>
      {children}
    </RouteStudyEditAccess>
  );
};

/** Wraps an edit form: a caller without edit access reads why the form is not shown. */
export const StudyEditForm = ({ children }: { children: ReactNode }) => (
  <StudyEditOnly
    denied={
      <Card className="m-6 p-4">
        <p role="status">
          Editing this study needs the study-editor or principal-investigator
          grant, or the administrator role in its team.
        </p>
      </Card>
    }
  >
    {children}
  </StudyEditOnly>
);
