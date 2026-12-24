// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { renderToStaticMarkup } from "react-dom/server";
import { expect, it, vi } from "vitest";
import {
  deleteStudiesByStudyIdComponentsByComponentIdSchedulesByScheduleId,
  patchStudiesByStudyId,
  postStudiesByStudyIdComponentsByComponentIdSchedules,
  putStudiesByStudyIdComponentsByComponentIdSchedulesByScheduleId,
  putStudiesByStudyIdComponentsInformationalByComponentId,
  putStudiesByStudyIdComponentsQuestionnaireByComponentId,
} from "../api/generated/sdk.gen";
import {
  healthDataRetrieveQueryOptions,
  informationalRetrieveQueryOptions,
  questionnaireRetrieveQueryOptions,
  scheduleListQueryOptions,
  useCreateScheduleMutation,
  useDeleteScheduleMutation,
  useUpdateInformationalMutation,
  useUpdateQuestionnaireMutation,
  useUpdateScheduleMutation,
} from "./component";
import { useUpdateStudyMutation } from "./study";

vi.mock("../api/client", async () => ({
  client: (await import("../api/generated/client.gen")).client,
}));
vi.mock("../api/generated/sdk.gen", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../api/generated/sdk.gen")>()),
  deleteStudiesByStudyIdComponentsByComponentIdSchedulesByScheduleId: vi.fn(),
  patchStudiesByStudyId: vi.fn(),
  postStudiesByStudyIdComponentsByComponentIdSchedules: vi.fn(),
  putStudiesByStudyIdComponentsByComponentIdSchedulesByScheduleId: vi.fn(),
  putStudiesByStudyIdComponentsInformationalByComponentId: vi.fn(),
  putStudiesByStudyIdComponentsQuestionnaireByComponentId: vi.fn(),
}));

const path = { studyId: "study", componentId: "component" };
const information = informationalRetrieveQueryOptions(path).queryKey;
const questionnaire = questionnaireRetrieveQueryOptions(path).queryKey;
const healthData = healthDataRetrieveQueryOptions(path).queryKey;
const schedules = scheduleListQueryOptions(path).queryKey;

const signal = () => new AbortController().signal;
const useQuestionnaireUpdate = () => {
  const { mutateAsync } = useUpdateQuestionnaireMutation(() => undefined);
  return {
    mutateAsync: () =>
      mutateAsync({
        path,
        body: { name: "Questionnaire", data: { questionnaire: "{}" } },
        signal: signal(),
        owner: signal(),
      } as Parameters<typeof mutateAsync>[0]),
  };
};

it.each([
  [
    "study language",
    useUpdateStudyMutation,
    [information, questionnaire, healthData, schedules],
  ],
  ["information", useUpdateInformationalMutation, [schedules]],
  ["questionnaire", useQuestionnaireUpdate, [schedules]],
  ["new schedule", useCreateScheduleMutation, [information, questionnaire]],
  ["schedule", useUpdateScheduleMutation, [information, questionnaire]],
  ["deleted schedule", useDeleteScheduleMutation, [information, questionnaire]],
] as const)(
  "refreshes the revision of the other open forms after an edit (%s)",
  async (_edit, useEdit, others) => {
    const accepted = {
      data: { id: path.componentId, draftRevision: "next" },
      request: new Request("https://api.example.test/"),
      response: new Response(),
    } as never;
    for (const operation of [
      deleteStudiesByStudyIdComponentsByComponentIdSchedulesByScheduleId,
      patchStudiesByStudyId,
      postStudiesByStudyIdComponentsByComponentIdSchedules,
      putStudiesByStudyIdComponentsByComponentIdSchedulesByScheduleId,
      putStudiesByStudyIdComponentsInformationalByComponentId,
      putStudiesByStudyIdComponentsQuestionnaireByComponentId,
    ])
      vi.mocked(operation).mockResolvedValue(accepted);

    const cache = new QueryClient();
    for (const key of [information, questionnaire, healthData, schedules])
      cache.setQueryData(key as readonly unknown[], {
        draftRevision: "loaded",
      });

    let edit: (() => Promise<unknown>) | undefined;
    const Page = () => {
      const { mutateAsync } = useEdit();
      edit = () => mutateAsync({ path } as never);
      return null;
    };
    renderToStaticMarkup(
      <QueryClientProvider client={cache}>
        <Page />
      </QueryClientProvider>,
    );
    await edit?.();

    for (const key of others)
      expect(
        cache.getQueryState(key as readonly unknown[])?.isInvalidated,
      ).toBe(true);
  },
);
