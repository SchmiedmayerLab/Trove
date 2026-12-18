//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { createFileRoute } from "@tanstack/react-router";
import type { ReactNode } from "react";
import { StudyEditableView } from "@/components/interfaces/StudyEditAccess/StudyEditAccess";
import { SaveButton } from "@/components/ui/SaveButton";
import { normalizeComponentType } from "@/lib/api/types";
import { useLocale } from "@/lib/locale";
import {
  loadComponentDraft,
  useUpdateInformationalMutation,
  useUpdateHealthDataMutation,
} from "@/lib/queries/component";
import { useHealthDataForm } from "../../lib/useHealthDataForm";
import { useInformationForm } from "../../lib/useInformationForm";
import { useQuestionnaireForm } from "../../lib/useQuestionnaireForm";
import { ComponentPageShell } from "../components/ComponentPageShell";
import { EditComponentLayout } from "../components/EditComponentLayout";
import { HealthDataComponentForm } from "../components/HealthDataComponentForm";
import { InformationComponentForm } from "../components/InformationComponentForm";
import { QuestionnaireComponentForm } from "../components/QuestionnaireComponentForm";

const EditInformationPage = () => {
  const params = Route.useParams();
  const { locale } = useLocale();
  const { form, toInput, getDraftHeaders } = useInformationForm(locale);
  const mutation = useUpdateInformationalMutation();

  const handleSubmit = form.handleSubmit((data) => {
    mutation.mutate(
      {
        path: { studyId: params.study, componentId: params.component },
        headers: getDraftHeaders(),
        body: toInput(data),
      },
      {
        onSuccess: () => {
          form.reset(form.getValues());
        },
      },
    );
  });

  return (
    <ComponentPageShell
      form={form}
      mutation={mutation}
      onSubmit={handleSubmit}
      layout={EditComponentLayout}
    >
      <InformationComponentForm form={form} onSubmit={handleSubmit} />
    </ComponentPageShell>
  );
};

const EditQuestionnairePage = () => {
  const params = Route.useParams();
  const {
    form,
    mutation,
    onSubmit,
    componentData,
    savedRevision,
    visitRef,
    hasConflict,
    isSaving,
  } = useQuestionnaireForm({
    studyId: params.study,
    componentId: params.component,
  });
  const { isDirty } = form.formState;

  return (
    <ComponentPageShell
      form={form}
      mutation={mutation}
      onSubmit={onSubmit}
      layout={EditComponentLayout}
      saveButton={
        <SaveButton
          key={`${isDirty}:${mutation.status}`}
          size="sm"
          className="text-sm"
          onClick={onSubmit}
          disabled={isSaving || hasConflict || !isDirty}
          isPending={isSaving}
          isSuccess={mutation.isSuccess && !isSaving && !isDirty}
          isError={mutation.isError}
        />
      }
    >
      <QuestionnaireComponentForm
        form={form}
        onSubmit={onSubmit}
        visitRef={visitRef}
        saved={{
          studyId: params.study,
          componentId: params.component,
          revision: savedRevision,
          component: componentData,
          groupId: params.group,
        }}
      />
    </ComponentPageShell>
  );
};

const HealthDataEditLayout = (props: {
  saveButton: ReactNode;
  children: ReactNode;
}) => <EditComponentLayout showScheduleButton={false} {...props} />;

const EditHealthDataPage = () => {
  const params = Route.useParams();
  const { form, toInput, getDraftHeaders } = useHealthDataForm();
  const mutation = useUpdateHealthDataMutation();

  const handleSubmit = form.handleSubmit((data) => {
    mutation.mutate(
      {
        path: { studyId: params.study, componentId: params.component },
        headers: getDraftHeaders(),
        body: toInput(data),
      },
      {
        onSuccess: () => {
          form.reset(form.getValues());
        },
      },
    );
  });

  return (
    <ComponentPageShell
      form={form}
      mutation={mutation}
      onSubmit={handleSubmit}
      layout={HealthDataEditLayout}
    >
      <HealthDataComponentForm form={form} onSubmit={handleSubmit} />
    </ComponentPageShell>
  );
};

const EditComponentRoute = () => {
  const { group, study, componentType, component } = Route.useParams();
  const normalized = normalizeComponentType(componentType);

  switch (normalized) {
    case "informational":
      return <EditInformationPage />;
    case "questionnaire":
      return (
        <EditQuestionnairePage
          key={JSON.stringify([group, study, component])}
        />
      );
    case "health-data":
      return <EditHealthDataPage />;
    default: {
      const _exhaustiveCheck: never = normalized;
      return _exhaustiveCheck;
    }
  }
};

export const Route = createFileRoute(
  "/(dashboard)/$group/$study/configuration/components/$componentType/$component",
)({
  beforeLoad: ({ context: { queryClient }, params }) =>
    loadComponentDraft(
      queryClient,
      { studyId: params.study, componentId: params.component },
      normalizeComponentType(params.componentType),
    ),
  component: () => (
    <StudyEditableView>
      <EditComponentRoute />
    </StudyEditableView>
  ),
});
