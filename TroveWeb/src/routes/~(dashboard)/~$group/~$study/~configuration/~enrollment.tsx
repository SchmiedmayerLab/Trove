//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { SaveButton } from "@schmiedmayerlab/grove-design-system";
import { createFileRoute } from "@tanstack/react-router";
import { useHotkeys } from "react-hotkeys-hook";
import { NavigationBlocker } from "@/components/interfaces/NavigationBlocker";
import { SavingFieldset } from "@/components/ui/SavingFieldset";
import { useUpdateStudyMutation } from "@/lib/queries/study";
import { EnrollmentForm } from "./components/EnrollmentForm";
import { EnrollmentLayout } from "./components/EnrollmentLayout";
import { InvitationCodesCard } from "./components/InvitationCodesCard/InvitationCodesCard";
import { useEnrollmentForm } from "./lib/useEnrollmentForm";

const EnrollmentRouteComponent = () => {
  const params = Route.useParams();
  const { form, studyResponse, getDraftHeaders } = useEnrollmentForm();
  const updateStudy = useUpdateStudyMutation();

  const handleSubmit = form.handleSubmit((data) => {
    if (updateStudy.isPending) return;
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

  useHotkeys(
    "meta+enter",
    () => void handleSubmit(),
    { enableOnFormTags: ["input", "textarea"] },
    [handleSubmit],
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
      <SavingFieldset
        className="flex max-w-7xl flex-col gap-8 p-6"
        isSaving={updateStudy.isPending}
      >
        <EnrollmentForm form={form} onSubmit={handleSubmit} />
        {requiresCodes && <InvitationCodesCard studyId={params.study} />}
      </SavingFieldset>
      <NavigationBlocker shouldBlock={form.formState.isDirty} />
    </EnrollmentLayout>
  );
};

export const Route = createFileRoute(
  "/(dashboard)/$group/$study/configuration/enrollment",
)({
  component: EnrollmentRouteComponent,
});
