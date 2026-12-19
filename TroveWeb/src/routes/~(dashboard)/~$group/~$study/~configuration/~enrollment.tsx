//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { createFileRoute } from "@tanstack/react-router";
import { useHotkeys } from "react-hotkeys-hook";
import { NavigationBlocker } from "@/components/interfaces/NavigationBlocker";
import {
  StudyEditableView,
  StudyEditOnly,
} from "@/components/interfaces/StudyEditAccess/StudyEditAccess";
import { SaveButton } from "@/components/ui/SaveButton";
import { useUpdateStudyMutation } from "@/lib/queries/study";
import { useStudyReadOnly } from "@/lib/studyReadOnly";
import { EnrollmentForm } from "./components/EnrollmentForm";
import { EnrollmentLayout } from "./components/EnrollmentLayout";
import { InvitationCodesCard } from "./components/InvitationCodesCard/InvitationCodesCard";
import { useEnrollmentForm } from "./lib/useEnrollmentForm";

const EnrollmentRouteComponent = () => {
  const params = Route.useParams();
  const { form, studyResponse, getDraftHeaders } = useEnrollmentForm();
  const updateStudy = useUpdateStudyMutation();

  const handleSubmit = form.handleSubmit((data) => {
    updateStudy.mutate(
      {
        path: { studyId: params.study },
        headers: getDraftHeaders(),
        body: {
          enrollmentPeriod: data.enrollmentPeriod,
          enrollmentConditions: data.enrollmentConditions,
          visibility: data.visibility,
          participationCriterion: data.participationCriterion ?? {
            type: "all",
            criteria: [],
          },
        },
      },
      {
        onSuccess: (updatedStudy) => {
          form.reset({
            enrollmentPeriod: updatedStudy.enrollmentPeriod,
            enrollmentConditions: updatedStudy.enrollmentConditions,
            visibility: updatedStudy.visibility,
            participationCriterion: updatedStudy.participationCriterion,
          });
        },
      },
    );
  });

  const readOnly = useStudyReadOnly();
  useHotkeys(
    "meta+enter",
    () => void handleSubmit(),
    { enableOnFormTags: ["input", "textarea"], enabled: !readOnly },
    [form, readOnly],
  );

  const requiresCodes =
    studyResponse?.enrollmentConditions === "requiresInvitationCode";

  return (
    <EnrollmentLayout
      saveButton={
        <SaveButton
          size="sm"
          className="text-sm"
          onClick={handleSubmit}
          isPending={updateStudy.isPending}
          isSuccess={updateStudy.isSuccess}
          isError={updateStudy.isError}
        />
      }
    >
      <div className="flex max-w-7xl flex-col gap-8 p-6">
        <EnrollmentForm form={form} onSubmit={handleSubmit} />
        {requiresCodes && (
          <StudyEditOnly>
            <InvitationCodesCard studyId={params.study} />
          </StudyEditOnly>
        )}
      </div>
      <NavigationBlocker shouldBlock={form.formState.isDirty} />
    </EnrollmentLayout>
  );
};

export const Route = createFileRoute(
  "/(dashboard)/$group/$study/configuration/enrollment",
)({
  component: () => (
    <StudyEditableView>
      <EnrollmentRouteComponent />
    </StudyEditableView>
  ),
});
