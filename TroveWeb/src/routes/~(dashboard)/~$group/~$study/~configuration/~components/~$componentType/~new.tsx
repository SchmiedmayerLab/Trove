//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { createFileRoute } from "@tanstack/react-router";
import { flushSync } from "react-dom";
import { normalizeComponentType } from "@/lib/api/types";
import { useLocale } from "@/lib/locale";
import {
  loadComponentDraft,
  useCreateInformationalMutation,
  useCreateQuestionnaireMutation,
  useCreateHealthDataMutation,
} from "@/lib/queries/component";
import { useHealthDataForm } from "../../lib/useHealthDataForm";
import { useInformationForm } from "../../lib/useInformationForm";
import { useNewQuestionnaireForm } from "../../lib/useQuestionnaireForm";
import { ComponentPageShell } from "../components/ComponentPageShell";
import { HealthDataComponentForm } from "../components/HealthDataComponentForm";
import { InformationComponentForm } from "../components/InformationComponentForm";
import { NewComponentLayout } from "../components/NewComponentLayout";
import { QuestionnaireComponentForm } from "../components/QuestionnaireComponentForm";

/**
 * Resets the created form and opens the component list. A link that the researcher chose during
 * the save is followed instead: it waits until the form counts as saved, so the reset renders first.
 */
const useFinishCreation = () => {
  const params = Route.useParams();
  const navigate = Route.useNavigate();
  return (resetForm: () => void) => {
    // eslint-disable-next-line @eslint-react/dom-no-flush-sync -- a waiting link must be released before the list opens
    flushSync(resetForm);
    void navigate({
      to: "/$group/$study/configuration/components",
      params: { group: params.group, study: params.study },
      ignoreBlocker: true,
    });
  };
};

const NewInformationPage = () => {
  const params = Route.useParams();
  const finishCreation = useFinishCreation();
  const { locale } = useLocale();
  const { form, toInput, getDraftHeaders } = useInformationForm(locale);
  const mutation = useCreateInformationalMutation();

  const handleSubmit = form.handleSubmit((data) => {
    mutation.mutate(
      {
        path: { studyId: params.study },
        headers: getDraftHeaders(),
        body: toInput(data),
      },
      {
        onSuccess: () => {
          finishCreation(() => form.reset(data));
        },
      },
    );
  });

  return (
    <ComponentPageShell
      form={form}
      mutation={mutation}
      onSubmit={handleSubmit}
      layout={NewComponentLayout}
    >
      <InformationComponentForm form={form} onSubmit={handleSubmit} />
    </ComponentPageShell>
  );
};

const NewQuestionnairePage = () => {
  const params = Route.useParams();
  const finishCreation = useFinishCreation();
  const { form, toInput, getDraftHeaders, visitRef } =
    useNewQuestionnaireForm();
  const mutation = useCreateQuestionnaireMutation();

  const handleSubmit = form.handleSubmit((data) => {
    mutation.mutate(
      {
        path: { studyId: params.study },
        headers: getDraftHeaders(),
        body: toInput(data),
      },
      {
        onSuccess: () => {
          finishCreation(() => form.reset(data));
        },
      },
    );
  });

  return (
    <ComponentPageShell
      form={form}
      mutation={mutation}
      onSubmit={handleSubmit}
      layout={NewComponentLayout}
    >
      <QuestionnaireComponentForm
        form={form}
        onSubmit={handleSubmit}
        visitRef={visitRef}
      />
    </ComponentPageShell>
  );
};

const NewHealthDataPage = () => {
  const params = Route.useParams();
  const finishCreation = useFinishCreation();
  const { form, toInput, getDraftHeaders } = useHealthDataForm();
  const mutation = useCreateHealthDataMutation();

  const handleSubmit = form.handleSubmit((data) => {
    mutation.mutate(
      {
        path: { studyId: params.study },
        headers: getDraftHeaders(),
        body: toInput(data),
      },
      {
        onSuccess: () => {
          finishCreation(() => form.reset(data));
        },
      },
    );
  });

  return (
    <ComponentPageShell
      form={form}
      mutation={mutation}
      onSubmit={handleSubmit}
      layout={NewComponentLayout}
    >
      <HealthDataComponentForm form={form} onSubmit={handleSubmit} />
    </ComponentPageShell>
  );
};

const NewComponentRoute = () => {
  const { componentType, group, study } = Route.useParams();
  const normalized = normalizeComponentType(componentType);

  switch (normalized) {
    case "informational":
      return <NewInformationPage />;
    case "questionnaire":
      return <NewQuestionnairePage key={JSON.stringify([group, study])} />;
    case "health-data":
      return <NewHealthDataPage />;
    default: {
      const _exhaustiveCheck: never = normalized;
      return _exhaustiveCheck;
    }
  }
};

export const Route = createFileRoute(
  "/(dashboard)/$group/$study/configuration/components/$componentType/new",
)({
  beforeLoad: ({ context: { queryClient }, params }) =>
    loadComponentDraft(
      queryClient,
      { studyId: params.study, componentId: "" },
      normalizeComponentType(params.componentType),
    ),
  component: NewComponentRoute,
});
