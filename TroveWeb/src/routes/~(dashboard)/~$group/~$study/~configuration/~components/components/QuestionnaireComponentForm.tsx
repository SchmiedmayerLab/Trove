//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import {
  Button,
  Field,
  Input,
  Textarea,
} from "@schmiedmayerlab/grove-design-system";
import {
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type BaseSyntheticEvent,
  type ChangeEvent,
  type RefObject,
} from "react";
import { QuestionnaireEditor } from "@/components/interfaces/QuestionnaireEditor/QuestionnaireEditor";
import { ValidationDiagnostics } from "@/components/interfaces/ValidationDiagnostics";
import { CardHeader } from "@/components/ui/Card";
import { FieldLabel } from "@/components/ui/FieldLabel";
import type {
  QuestionnaireComponentResponse,
  QuestionnaireValidation,
  ValidationDiagnostic,
} from "@/lib/api/generated/types.gen";
import { useValidateComponentMutation } from "@/lib/queries/component";
import { positionOfPath } from "@/lib/questionnaire/items";
import { reformatJson } from "@/lib/questionnaire/json";
import { questionnaireLanguages } from "@/lib/questionnaireLanguages";
import {
  questionnaireDiagnosticLocations,
  questionnaireFindingEvent,
} from "@/lib/validationDiagnostics";
import { enhanceField } from "@/utils/enhanceField";
import {
  isStaleValidation,
  shownValidation,
  validationMatchesQuestionnaire,
} from "../../lib/questionnaireForm";
import type { QuestionnaireForm } from "../../lib/useQuestionnaireForm";
import { LanguageApprovals } from "./LanguageApprovals";

const downloadFile = (content: string, filename: string) => {
  const blob = new Blob([content], { type: "application/json" });
  const url = URL.createObjectURL(blob);
  const link = document.createElement("a");
  link.href = url;
  link.download = filename;
  document.body.appendChild(link);
  link.click();
  document.body.removeChild(link);
  URL.revokeObjectURL(url);
};

/**
 * Validates the saved component and lists its findings. A result is shown only for the saved
 * revision it describes and only while there are no unsaved changes.
 */
const QuestionnaireValidationSection = ({
  studyId,
  componentId,
  savedRevision,
  hasUnsavedChanges,
  digestMatches,
  result,
  setResult,
  locate,
}: {
  studyId: string;
  componentId: string;
  savedRevision: string | undefined;
  hasUnsavedChanges: boolean;
  digestMatches: boolean;
  result: QuestionnaireValidation | undefined;
  setResult: (result: QuestionnaireValidation | undefined) => void;
  locate: (
    diagnostic: ValidationDiagnostic,
  ) => { target: string; show: () => void } | undefined;
}) => {
  const validate = useValidateComponentMutation();
  const shown =
    digestMatches ?
      shownValidation(result, savedRevision, hasUnsavedChanges)
    : undefined;

  return (
    <div className="border-border-tertiary grid gap-3 border-t px-6 pt-6">
      <FieldLabel
        title="Validation"
        description="Checks the saved questionnaire with the FHIR Validator, the Grove questionnaire rules and the study app's supported features. Publishing validates the draft again."
      />
      {hasUnsavedChanges && (
        <p className="text-text-secondary text-sm">
          Save your changes to validate them.
        </p>
      )}
      <div>
        <Button
          type="button"
          size="xs"
          variant="outlineBg"
          disabled={hasUnsavedChanges || validate.isPending}
          isPending={validate.isPending}
          onClick={() => {
            setResult(undefined);
            validate.mutate(
              { path: { studyId, componentId } },
              { onSuccess: setResult },
            );
          }}
        >
          Validate saved questionnaire
        </Button>
      </div>
      {result &&
        !hasUnsavedChanges &&
        (!digestMatches ||
          isStaleValidation(result, savedRevision, hasUnsavedChanges)) && (
          <p role="status" className="text-text-secondary text-sm">
            The draft changed since this page loaded. Reload to see the current
            result.
          </p>
        )}
      {shown && (
        <ValidationDiagnostics
          key={`${shown.sha256}:${shown.draftRevision}`}
          title="Validation result"
          status={shown.status}
          diagnostics={shown.diagnostics}
          locate={locate}
          focusOnMount
        />
      )}
    </div>
  );
};

interface QuestionnaireComponentFormProps {
  form: QuestionnaireForm;
  onSubmit: (event?: BaseSyntheticEvent) => Promise<void>;
  visitRef: RefObject<AbortSignal | undefined>;
  /** The saved component to validate and its draft revision; omitted while creating one. */
  saved?: {
    studyId: string;
    componentId: string;
    revision: string | undefined;
    component?: QuestionnaireComponentResponse;
    groupId: string;
  };
}

export const QuestionnaireComponentForm = ({
  form,
  onSubmit,
  visitRef,
  saved,
}: QuestionnaireComponentFormProps) => {
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const uploadVersionRef = useRef(0);
  const questionnaireJson = form.watch("questionnaire");
  const savedJson = form.formState.defaultValues?.questionnaire;
  const componentId = saved?.componentId;
  const hasUnsavedChanges = form.formState.isDirty;
  const [result, setResult] = useState<QuestionnaireValidation>();
  const validationResult =
    result?.componentId === saved?.component?.id ? result : undefined;
  const digestMatches = validationMatchesQuestionnaire(
    validationResult,
    saved?.component,
    questionnaireJson,
  );
  const visibleValidation =
    saved && digestMatches ?
      shownValidation(validationResult, saved.revision, hasUnsavedChanges)
    : undefined;
  const resourceRef = useRef<HTMLDivElement>(null);
  const [reveal, setReveal] = useState<{
    componentId: string | undefined;
    position?: readonly number[];
    text: string;
    nonce: number;
    range?: [number, number];
  }>();

  const locations = useMemo(
    () =>
      visibleValidation ?
        questionnaireDiagnosticLocations(questionnaireJson)
      : undefined,
    [questionnaireJson, visibleValidation],
  );
  const locate = (diagnostic: ValidationDiagnostic) => {
    const range = locations?.(diagnostic.path);
    const position = positionOfPath(diagnostic.path);
    if (!range && !position) return undefined;
    return {
      target: diagnostic.path,
      show: () =>
        setReveal((previous) => ({
          componentId,
          position,
          text: questionnaireJson,
          nonce: (previous?.nonce ?? 0) + 1,
          range,
        })),
    };
  };
  useLayoutEffect(() => {
    const resource = resourceRef.current;
    const showPublicationFinding = (event: Event) => {
      if (!(event instanceof CustomEvent) || typeof event.detail !== "string")
        return;
      const path = event.detail;
      const range =
        hasUnsavedChanges ? undefined : (
          questionnaireDiagnosticLocations(questionnaireJson)?.(path)
        );
      setReveal((previous) => ({
        componentId,
        text: questionnaireJson,
        nonce: (previous?.nonce ?? 0) + 1,
        range,
      }));
      event.preventDefault();
    };
    resource?.addEventListener(
      questionnaireFindingEvent,
      showPublicationFinding,
    );
    return () =>
      resource?.removeEventListener(
        questionnaireFindingEvent,
        showPublicationFinding,
      );
  }, [componentId, questionnaireJson, hasUnsavedChanges]);

  const activeReveal =
    reveal?.componentId === componentId && reveal?.text === questionnaireJson ?
      reveal
    : undefined;

  const setQuestionnaireJson = (json: string) => {
    uploadVersionRef.current++;
    form.setValue("questionnaire", json, {
      shouldDirty: true,
      shouldTouch: true,
      shouldValidate: true,
    });
    form.clearErrors("questionnaire");
  };

  const setQuestionnaireError = (message: string) => {
    form.setError("questionnaire", { message });
  };

  const handleFileUpload = async (event: ChangeEvent<HTMLInputElement>) => {
    const input = event.currentTarget;
    const file = input.files?.[0];
    input.value = "";
    const version = ++uploadVersionRef.current;
    const signal = visitRef.current;
    if (!file || !signal || signal.aborted) return;
    const originalText = form.getValues("questionnaire");
    const isCurrent = () =>
      !signal.aborted &&
      uploadVersionRef.current === version &&
      form.getValues("questionnaire") === originalText;

    try {
      const text = await file.text();
      if (!isCurrent()) return;
      JSON.parse(text);
      setQuestionnaireJson(text);
    } catch {
      if (!isCurrent()) return;
      setQuestionnaireError(
        "Invalid JSON file. Please upload a valid JSON document.",
      );
    }
  };

  const handleDownload = () => {
    if (!questionnaireJson.trim()) {
      setQuestionnaireError("There is no JSON to download yet.");
      return;
    }

    downloadFile(questionnaireJson, "questionnaire.json");
    form.clearErrors("questionnaire");
  };

  const handleFormat = () => {
    if (!questionnaireJson.trim()) return;

    try {
      setQuestionnaireJson(reformatJson(questionnaireJson));
    } catch {
      setQuestionnaireError(
        "Fix invalid JSON or duplicate keys before formatting.",
      );
    }
  };

  const languages = questionnaireLanguages(questionnaireJson);
  const admitted =
    form.watch("administrationLanguages") ??
    (languages?.base ? [languages.base] : []);
  const choices = [
    ...new Set([
      ...(languages?.base ? [languages.base] : []),
      ...(languages?.translations ?? []),
      ...admitted,
    ]),
  ];

  return (
    <>
      <CardHeader
        title="Questionnaire component"
        description="Collect questionnaire responses from participants."
      />
      <form onSubmit={onSubmit} className="py-6">
        <Field
          control={form.control}
          name="name"
          label={
            <FieldLabel
              title="Name"
              description="An internal identifier for this component."
            />
          }
          className="border-border-tertiary border-b px-6"
          render={({ field }) => <Input {...enhanceField(field)} />}
        />
      </form>
      <div
        ref={resourceRef}
        id="questionnaire-resource"
        tabIndex={-1}
        className="px-6 pt-6"
      >
        <QuestionnaireEditor
          key={componentId}
          text={questionnaireJson}
          savedText={savedJson}
          onChange={setQuestionnaireJson}
          reveal={activeReveal}
          findings={visibleValidation?.diagnostics}
          jsonView={
            <Field
              control={form.control}
              name="questionnaire"
              label={
                <FieldLabel
                  title="FHIR questionnaire JSON"
                  description="One FHIR Questionnaire for every language: Questionnaire.language names the base language, and translation extensions carry the others. Upload and download keep the text without reformatting."
                />
              }
              className=""
              render={({ field }) => (
                <div>
                  <Textarea
                    {...field}
                    onChange={(event) => {
                      uploadVersionRef.current++;
                      field.onChange(event);
                    }}
                    rows={10}
                    className="w-full font-mono"
                  />
                  {languages ?
                    <dl className="text-text-secondary grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 pt-3 text-sm">
                      <dt className="font-medium">Base language</dt>
                      <dd>{languages.base ?? "Not named"}</dd>
                      <dt className="font-medium">Translations</dt>
                      <dd>
                        {languages.translations.length > 0 ?
                          languages.translations.join(", ")
                        : "None"}
                      </dd>
                    </dl>
                  : <p className="text-text-secondary pt-3 text-sm">
                      Invalid JSON
                    </p>
                  }
                  <div className="flex flex-wrap justify-end gap-2 pt-4">
                    <input
                      ref={fileInputRef}
                      type="file"
                      accept="application/json,application/fhir+json"
                      className="hidden"
                      onChange={handleFileUpload}
                    />
                    <Button
                      type="button"
                      size="xs"
                      variant="outlineBg"
                      onClick={() => fileInputRef.current?.click()}
                    >
                      Upload JSON
                    </Button>
                    <Button
                      type="button"
                      size="xs"
                      variant="outlineBg"
                      onClick={handleDownload}
                    >
                      Download JSON
                    </Button>
                    <Button
                      type="button"
                      size="xs"
                      variant="outlineBg"
                      onClick={handleFormat}
                    >
                      Format JSON
                    </Button>
                  </div>
                </div>
              )}
            />
          }
        />
      </div>
      <fieldset
        className="grid gap-2 px-6 pt-4"
        id="administrationLanguages"
        tabIndex={-1}
      >
        <legend>Administration languages</legend>
        {choices.map((language) => (
          <label key={language}>
            <input
              type="checkbox"
              checked={admitted.includes(language)}
              disabled={!admitted.includes(language) && admitted.length >= 64}
              onChange={(event) =>
                form.setValue(
                  "administrationLanguages",
                  event.target.checked ?
                    [...admitted, language]
                  : admitted.filter((value) => value !== language),
                  { shouldDirty: true, shouldValidate: true },
                )
              }
            />{" "}
            {language}
          </label>
        ))}
      </fieldset>
      {saved?.component && (
        <LanguageApprovals
          studyId={saved.studyId}
          groupId={saved.groupId}
          component={saved.component}
          dirty={
            form.formState.isDirty ||
            questionnaireJson !== saved.component.data.questionnaire
          }
        />
      )}
      {saved && (
        <QuestionnaireValidationSection
          studyId={saved.studyId}
          componentId={saved.componentId}
          savedRevision={saved.revision}
          hasUnsavedChanges={hasUnsavedChanges}
          digestMatches={digestMatches}
          result={validationResult}
          setResult={setResult}
          locate={locate}
        />
      )}
    </>
  );
};
