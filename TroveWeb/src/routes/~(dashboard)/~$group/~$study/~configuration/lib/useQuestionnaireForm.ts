//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { useForm } from "@schmiedmayerlab/grove-design-system";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { useParams, useRouter } from "@tanstack/react-router";
import {
  useEffect,
  useEffectEvent,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type BaseSyntheticEvent,
} from "react";
import { apiSessionSignal } from "@/lib/api/client";
import {
  questionnaireRetrieveQueryOptions,
  refreshQuestionnaireDraft,
  useUpdateQuestionnaireMutation,
} from "@/lib/queries/component";
import { draftHeaders, useDraftFormSnapshot } from "@/lib/queries/draft";
import { studyResponseQueryOptions } from "@/lib/queries/study";
import {
  emptyQuestionnaireForm,
  questionnaireFormSchema,
  questionnaireFormValues,
  questionnaireInput,
} from "./questionnaireForm";

export const useNewQuestionnaireForm = () => {
  const { study } = useParams({ strict: false });
  const { visitRef } = useQuestionnaireVisit();
  const { data: snapshot } = useQuery({
    ...studyResponseQueryOptions({ studyId: study ?? "" }),
    enabled: !!study,
  });
  const form = useForm({
    formSchema: questionnaireFormSchema,
    defaultValues: emptyQuestionnaireForm,
  });
  const getSnapshot = useDraftFormSnapshot(
    snapshot,
    study ?? "",
    form.formState.isDirty,
    () => form.reset(emptyQuestionnaireForm),
  );

  return {
    form,
    visitRef,
    toInput: questionnaireInput,
    getDraftHeaders: () => draftHeaders(getSnapshot().draftRevision),
  };
};

/** Pending edits and saves belong to the mounted editor, its visit and its API session. */
const useQuestionnaireVisit = (onStart?: (signal: AbortSignal) => void) => {
  const router = useRouter();
  const visitRef = useRef<AbortSignal | undefined>(undefined);
  const ownerRef = useRef<AbortSignal | undefined>(undefined);
  const notifyStart = useEffectEvent((signal: AbortSignal) =>
    onStart?.(signal),
  );
  useLayoutEffect(() => {
    const owner = new AbortController();
    const session = AbortSignal.any([apiSessionSignal(), owner.signal]);
    ownerRef.current = session;
    const pathname = router.state.location.pathname;
    let controller: AbortController | undefined;
    const start = () => {
      if (controller || session.aborted) return;
      controller = new AbortController();
      const signal = AbortSignal.any([session, controller.signal]);
      visitRef.current = signal;
      notifyStart(signal);
    };
    const end = () => {
      controller?.abort();
      controller = undefined;
      visitRef.current = undefined;
    };
    start();
    const unsubscribe = router.subscribe(
      "onBeforeNavigate",
      ({ toLocation }) => {
        if (toLocation.pathname === pathname) start();
        else end();
      },
    );
    const resume = (event: PageTransitionEvent) => {
      if (event.persisted && router.state.location.pathname === pathname)
        start();
    };
    window.addEventListener("pagehide", end);
    window.addEventListener("pageshow", resume);
    return () => {
      owner.abort();
      ownerRef.current = undefined;
      unsubscribe();
      window.removeEventListener("pagehide", end);
      window.removeEventListener("pageshow", resume);
      end();
    };
  }, [router]);
  return { visitRef, ownerRef };
};

/** Edits the component's one multilingual FHIR Questionnaire as JSON text. */
export const useQuestionnaireForm = ({
  studyId,
  componentId,
}: {
  studyId: string;
  componentId: string;
}) => {
  const queryClient = useQueryClient();
  const options = useMemo(
    () => questionnaireRetrieveQueryOptions({ studyId, componentId }),
    [studyId, componentId],
  );
  const { data: snapshot } = useQuery(options);
  const [saved, setSaved] = useState(snapshot);
  const baselineRef = useRef(snapshot);
  const observedSnapshotRef = useRef(snapshot);
  const submittingRef = useRef(false);
  const [isSaving, setIsSaving] = useState(false);
  const conflictRef = useRef(false);
  const [hasConflict, setHasConflict] = useState(false);
  const pendingRefreshRef = useRef<{ visit?: AbortSignal } | undefined>(
    undefined,
  );
  const [refreshCount, setRefreshCount] = useState(0);
  const refreshAcknowledgement = (visit: AbortSignal) => {
    const pending = pendingRefreshRef.current;
    if (!pending || pending.visit === visit || conflictRef.current) return;
    pending.visit = visit;
    void refreshQuestionnaireDraft(
      queryClient,
      { studyId, componentId },
      visit,
    ).then(
      () => {
        if (visit.aborted || pendingRefreshRef.current !== pending) return;
        pendingRefreshRef.current = undefined;
        // The cache can reuse the earlier object for an identical response.
        observedSnapshotRef.current = undefined;
        setRefreshCount((count) => count + 1);
      },
      () => undefined,
    );
  };
  const { visitRef, ownerRef } = useQuestionnaireVisit(refreshAcknowledgement);
  const mutation = useUpdateQuestionnaireMutation(() => {
    // The loaded form survives a BFCache restore, even though its visit signal changes.
    conflictRef.current = true;
    setHasConflict(true);
  });
  const form = useForm({
    formSchema: questionnaireFormSchema,
    defaultValues:
      snapshot ? questionnaireFormValues(snapshot) : emptyQuestionnaireForm,
  });
  const { isDirty } = form.formState;
  const { reset, setValue } = form;

  useEffect(() => {
    const signal = visitRef.current;
    if (
      !snapshot ||
      snapshot === observedSnapshotRef.current ||
      !signal ||
      signal.aborted ||
      submittingRef.current ||
      conflictRef.current ||
      isDirty ||
      snapshot !== queryClient.getQueryData(options.queryKey)
    )
      return;
    observedSnapshotRef.current = snapshot;
    baselineRef.current = snapshot;
    reset(questionnaireFormValues(snapshot));
    // Keep the revision and metadata together with the values that were loaded.
    setSaved(snapshot);
  }, [
    snapshot,
    isDirty,
    isSaving,
    refreshCount,
    reset,
    visitRef,
    queryClient,
    options.queryKey,
  ]);

  const onSubmit = async (event?: BaseSyntheticEvent) => {
    event?.preventDefault();
    const baseline = baselineRef.current;
    const signal = visitRef.current;
    const owner = ownerRef.current;
    if (
      !baseline ||
      !signal ||
      !owner ||
      signal.aborted ||
      !isDirty ||
      submittingRef.current ||
      conflictRef.current
    )
      return;
    const isActive = () => !signal.aborted;
    submittingRef.current = true;
    setIsSaving(true);
    try {
      await form.handleSubmit(async (submitted) => {
        if (!isActive()) return;
        const acknowledged = await mutation
          .mutateAsync({
            path: { studyId, componentId },
            headers: draftHeaders(baseline.draftRevision),
            body: questionnaireInput(submitted),
            signal,
            owner,
          })
          .catch(() => undefined); // The mutation owns request errors and the 412 fence.
        if (!acknowledged || !isActive()) return;
        const current = form.getValues();
        const nameChanged = current.name !== submitted.name;
        const textChanged = current.questionnaire !== submitted.questionnaire;
        const languagesChanged =
          JSON.stringify(current.administrationLanguages) !==
          JSON.stringify(submitted.administrationLanguages);
        // The PUT establishes the baseline. The cache may still hold a read
        // from before the write, so only newer observations can replace it.
        observedSnapshotRef.current = queryClient.getQueryData(
          options.queryKey,
        );
        baselineRef.current = acknowledged;
        setSaved(acknowledged);
        reset(questionnaireFormValues(acknowledged), { keepErrors: true });
        const dirty = { shouldDirty: true, shouldValidate: true };
        if (nameChanged) setValue("name", current.name, dirty);
        if (textChanged)
          setValue("questionnaire", current.questionnaire, dirty);
        if (languagesChanged) {
          setValue(
            "administrationLanguages",
            current.administrationLanguages,
            dirty,
          );
        }
        // The write is complete. A new visit can retry its unresolved read.
        pendingRefreshRef.current = {};
        refreshAcknowledgement(signal);
      })(event);
    } finally {
      submittingRef.current = false;
      setIsSaving(false);
    }
  };

  return {
    form,
    visitRef,
    isSaving,
    hasConflict,
    mutation,
    onSubmit,
    componentData: saved,
    savedRevision: saved?.draftRevision,
  };
};

export type QuestionnaireForm = ReturnType<typeof useQuestionnaireForm>["form"];
