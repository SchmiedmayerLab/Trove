//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import {
  queryOptions,
  useMutation,
  type QueryClient,
} from "@tanstack/react-query";
import { ApiError, client } from "../api/client";
import {
  getStudiesByStudyIdComponentsOptions,
  getStudiesByStudyIdComponentsInformationalByComponentIdOptions,
  getStudiesByStudyIdComponentsQuestionnaireByComponentIdOptions,
  getStudiesByStudyIdComponentsHealthDataByComponentIdOptions,
  getStudiesByStudyIdComponentsByComponentIdSchedulesOptions,
  deleteStudiesByStudyIdComponentsByComponentIdMutation,
  postStudiesByStudyIdComponentsByComponentIdSchedulesMutation,
  postStudiesByStudyIdComponentsInformationalMutation,
  postStudiesByStudyIdComponentsQuestionnaireMutation,
  postStudiesByStudyIdComponentsHealthDataMutation,
  putStudiesByStudyIdComponentsInformationalByComponentIdMutation,
  putStudiesByStudyIdComponentsHealthDataByComponentIdMutation,
  putStudiesByStudyIdComponentsByComponentIdSchedulesByScheduleIdMutation,
  deleteStudiesByStudyIdComponentsByComponentIdSchedulesByScheduleIdMutation,
  approveQuestionnaireLanguageMutation,
  revokeQuestionnaireLanguageApprovalMutation,
  validateStudyComponentMutation,
} from "../api/generated/@tanstack/react-query.gen";
import {
  getStudiesByStudyIdComponents,
  getStudiesByStudyIdComponentsInformationalByComponentId,
  getStudiesByStudyIdComponentsQuestionnaireByComponentId,
  getStudiesByStudyIdComponentsHealthDataByComponentId,
  getStudiesByStudyIdComponentsByComponentIdSchedules,
  putStudiesByStudyIdComponentsQuestionnaireByComponentId,
  type Options,
} from "../api/generated/sdk.gen";
import type {
  PutStudiesByStudyIdComponentsQuestionnaireByComponentIdData,
  QuestionnaireComponentResponse,
} from "../api/generated/types.gen";
import type { ComponentType } from "../api/types";
import { draftSnapshotQueryOptions, readDraftSnapshot } from "./draft";
import {
  createMutationHook,
  onMutationError,
  useInvalidateFn,
} from "./mutationCallbacks";
import { studyResponseQueryOptions } from "./study";

// --- Queries ---

/** Establish the editing snapshot before any component fields can be changed. */
export const loadComponentDraft = async (
  queryClient: QueryClient,
  path: { studyId: string; componentId: string },
  type: ComponentType,
) => {
  switch (type) {
    case "informational":
      await queryClient.query(informationalRetrieveQueryOptions(path));
      break;
    case "questionnaire":
      if (path.componentId) {
        await queryClient.query(questionnaireRetrieveQueryOptions(path));
      } else {
        await queryClient.query(
          studyResponseQueryOptions({ studyId: path.studyId }),
        );
      }
      break;
    case "health-data":
      await queryClient.query(healthDataRetrieveQueryOptions(path));
      break;
  }
  if (path.componentId && type !== "health-data") {
    await queryClient.query(scheduleListQueryOptions(path));
  }
};

/** Load the deletion target before showing confirmation, never at mutation time. */
export const readComponentDeletionSnapshot = async (
  studyId: string,
  componentId: string,
) => {
  const snapshot = await readDraftSnapshot(
    studyId,
    async (signal) =>
      (
        await getStudiesByStudyIdComponents({
          path: { studyId },
          signal,
          throwOnError: true,
        })
      ).data,
  );
  const component = snapshot.value.find((value) => value.id === componentId);
  if (!component)
    throw new Error("This component no longer exists. Reload the draft.");
  return { draftRevision: snapshot.draftRevision, name: component.name };
};

export const componentListQueryOptions = ({ studyId }: { studyId: string }) =>
  getStudiesByStudyIdComponentsOptions({ path: { studyId } });

export const informationalRetrieveQueryOptions = ({
  studyId,
  componentId,
}: {
  studyId: string;
  componentId: string;
}) =>
  draftSnapshotQueryOptions(
    studyId,
    getStudiesByStudyIdComponentsInformationalByComponentIdOptions({
      path: { studyId, componentId },
    }).queryKey,
    async (signal) =>
      componentId ?
        (
          await getStudiesByStudyIdComponentsInformationalByComponentId({
            path: { studyId, componentId },
            signal,
            throwOnError: true,
          })
        ).data
      : undefined,
  );

const questionnaireDraftResponse = (
  component: QuestionnaireComponentResponse,
  componentId: string,
) => {
  if (
    !component.draftRevision ||
    component.id.toLowerCase() !== componentId.toLowerCase()
  ) {
    throw new Error(
      "The questionnaire response does not match this draft. Reload the draft.",
    );
  }
  return { ...component, draftRevision: component.draftRevision };
};

export const questionnaireRetrieveQueryOptions = (path: {
  studyId: string;
  componentId: string;
}) =>
  queryOptions({
    queryKey: [
      ...getStudiesByStudyIdComponentsQuestionnaireByComponentIdOptions({
        path,
      }).queryKey,
    ],
    queryFn: async ({ signal }) => {
      const { data } =
        await getStudiesByStudyIdComponentsQuestionnaireByComponentId({
          path,
          signal,
          cache: "no-store",
          throwOnError: true,
        });
      return questionnaireDraftResponse(data, path.componentId);
    },
  });

export const refreshQuestionnaireDraft = async (
  queryClient: QueryClient,
  path: { studyId: string; componentId: string },
  signal: AbortSignal,
) => {
  signal.throwIfAborted();
  const options = questionnaireRetrieveQueryOptions(path);
  const filter = { queryKey: options.queryKey, exact: true };
  // A GET already running when the PUT completed may describe the old draft.
  await queryClient.cancelQueries(filter);
  signal.throwIfAborted();
  const cancel = () => void queryClient.cancelQueries(filter);
  signal.addEventListener("abort", cancel, { once: true });
  try {
    const refreshed = await queryClient.query({
      ...options,
      staleTime: 0,
      retry: false,
      networkMode: "always",
    });
    signal.throwIfAborted();
    return refreshed;
  } finally {
    signal.removeEventListener("abort", cancel);
  }
};

export const healthDataRetrieveQueryOptions = ({
  studyId,
  componentId,
}: {
  studyId: string;
  componentId: string;
}) =>
  draftSnapshotQueryOptions(
    studyId,
    getStudiesByStudyIdComponentsHealthDataByComponentIdOptions({
      path: { studyId, componentId },
    }).queryKey,
    async (signal) =>
      componentId ?
        (
          await getStudiesByStudyIdComponentsHealthDataByComponentId({
            path: { studyId, componentId },
            signal,
            throwOnError: true,
          })
        ).data
      : undefined,
  );

export const scheduleListQueryOptions = ({
  studyId,
  componentId,
}: {
  studyId: string;
  componentId: string;
}) =>
  draftSnapshotQueryOptions(
    studyId,
    getStudiesByStudyIdComponentsByComponentIdSchedulesOptions({
      path: { studyId, componentId },
    }).queryKey,
    async (signal) =>
      (
        await getStudiesByStudyIdComponentsByComponentIdSchedules({
          path: { studyId, componentId },
          signal,
          throwOnError: true,
        })
      ).data,
  );

// --- Component mutations ---

/** Validates a component's saved resource; it changes nothing, so no read is invalidated. */
export const useValidateComponentMutation = createMutationHook(
  validateStudyComponentMutation,
  "Error validating questionnaire",
);

export const useDeleteComponentMutation = createMutationHook(
  deleteStudiesByStudyIdComponentsByComponentIdMutation,
  "Error deleting component",
  "getStudiesByStudyId",
  "getStudiesByStudyIdComponents",
);

export const useCreateInformationalMutation = createMutationHook(
  postStudiesByStudyIdComponentsInformationalMutation,
  "Error creating component",
  "getStudiesByStudyId",
  "getStudiesByStudyIdComponents",
);

export const useCreateQuestionnaireMutation = createMutationHook(
  postStudiesByStudyIdComponentsQuestionnaireMutation,
  "Error creating component",
  "getStudiesByStudyId",
  "getStudiesByStudyIdComponents",
);

export const useCreateHealthDataMutation = createMutationHook(
  postStudiesByStudyIdComponentsHealthDataMutation,
  "Error creating component",
  "getStudiesByStudyId",
  "getStudiesByStudyIdComponents",
);

export const useUpdateInformationalMutation = createMutationHook(
  putStudiesByStudyIdComponentsInformationalByComponentIdMutation,
  "Error updating component",
  "getStudiesByStudyId",
  "getStudiesByStudyIdComponents",
  "getStudiesByStudyIdComponentsInformationalByComponentId",
);

// Only a questionnaire PUT registers its request signal here. Observe a real
// conflict before the SDK waits for a body that the visit can cancel.
const questionnaireConflicts = new WeakMap<AbortSignal, () => void>();
client.interceptors.response.use((response, request, { signal }) => {
  if (response.status === 412 && request.method === "PUT" && signal)
    questionnaireConflicts.get(signal)?.();
  return response;
});

export const useUpdateQuestionnaireMutation = (onConflict: () => void) => {
  const invalidate = useInvalidateFn(
    "getStudiesByStudyId",
    "getStudiesByStudyIdComponents",
  );
  const reportError = onMutationError("Error updating component");
  return useMutation({
    mutationFn: async ({
      signal: visit,
      owner,
      ...options
    }: Pick<
      Options<PutStudiesByStudyIdComponentsQuestionnaireByComponentIdData>,
      "path" | "headers" | "body"
    > & {
      signal: AbortSignal;
      owner: AbortSignal;
    }) => {
      visit.throwIfAborted();
      const signal = AbortSignal.any([visit]);
      questionnaireConflicts.set(signal, () => {
        if (owner.aborted) return;
        onConflict();
        reportError(
          new ApiError({ status: 412, title: "The study draft has changed" }),
        );
      });
      try {
        const { data } =
          await putStudiesByStudyIdComponentsQuestionnaireByComponentId({
            ...options,
            signal,
            throwOnError: true,
          });
        return questionnaireDraftResponse(data, options.path.componentId);
      } finally {
        questionnaireConflicts.delete(signal);
      }
    },
    retry: false,
    onSuccess: (_component, { signal }) => {
      if (!signal.aborted) void invalidate();
    },
    onError: (error, { signal }) => {
      if (signal.aborted || (error instanceof ApiError && error.status === 412))
        return;
      reportError(error);
    },
  });
};

export const useUpdateHealthDataMutation = createMutationHook(
  putStudiesByStudyIdComponentsHealthDataByComponentIdMutation,
  "Error updating component",
  "getStudiesByStudyId",
  "getStudiesByStudyIdComponents",
  "getStudiesByStudyIdComponentsHealthDataByComponentId",
);

// --- Schedule mutations ---

export const useCreateScheduleMutation = createMutationHook(
  postStudiesByStudyIdComponentsByComponentIdSchedulesMutation,
  "Error creating schedule",
  "getStudiesByStudyId",
  "getStudiesByStudyIdComponentsByComponentIdSchedules",
);

export const useUpdateScheduleMutation = createMutationHook(
  putStudiesByStudyIdComponentsByComponentIdSchedulesByScheduleIdMutation,
  "Error updating schedule",
  "getStudiesByStudyId",
  "getStudiesByStudyIdComponentsByComponentIdSchedules",
);

export const useDeleteScheduleMutation = createMutationHook(
  deleteStudiesByStudyIdComponentsByComponentIdSchedulesByScheduleIdMutation,
  "Error deleting schedule",
  "getStudiesByStudyId",
  "getStudiesByStudyIdComponentsByComponentIdSchedules",
);

export const useApproveLanguage = createMutationHook(
  approveQuestionnaireLanguageMutation,
  "Error approving language",
  "getStudiesByStudyIdComponentsQuestionnaireByComponentId",
);
export const useRevokeLanguage = createMutationHook(
  revokeQuestionnaireLanguageApprovalMutation,
  "Error revoking approval",
  "getStudiesByStudyIdComponentsQuestionnaireByComponentId",
);
