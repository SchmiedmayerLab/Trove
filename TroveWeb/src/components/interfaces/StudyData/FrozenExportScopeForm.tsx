// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { Button, Input, Textarea } from "@schmiedmayerlab/grove-design-system";
import { useId, useRef, useState } from "react";
import type {
  FrozenExportScope,
  StudyDataVersions,
} from "@/lib/api/generated/types.gen";
import {
  type ExportScopeDraft,
  maxMeasurementSelectors,
  validateExportScope,
} from "./frozenExportScope";

const firstSelector = { id: 0, profile: "", token: "" };
const defaultDraft: ExportScopeDraft = {
  tasksAndQuestionnaires: true,
  clinicalDocuments: true,
  measurements: "all",
  selectors: [firstSelector],
  start: "",
  end: "",
  subjects: "",
  excludeAllSubjects: false,
};

export const FrozenExportScopeForm = ({
  busy,
  onCapture,
}: {
  busy: boolean;
  onCapture: (versions: StudyDataVersions, scope: FrozenExportScope) => void;
}) => {
  const formId = useId();
  const nextSelectorRef = useRef(1);
  const [draft, setDraft] = useState(defaultDraft);
  const [history, setHistory] = useState(false);
  const [error, setError] = useState<{ field: string; message: string }>();

  const change = (patch: Partial<ExportScopeDraft>) => {
    setDraft((current) => ({ ...current, ...patch }));
    setError(undefined);
  };

  const fieldId = (field: string) => `${formId}-${field}`;
  const fieldProps = (field: string, help?: string) => ({
    id: fieldId(field),
    "aria-invalid": error?.field === field || undefined,
    "aria-describedby":
      [help, error?.field === field ? fieldId("error") : undefined]
        .filter(Boolean)
        .join(" ") || undefined,
  });

  return (
    <form
      className="flex flex-col items-start gap-3"
      onSubmit={(event) => {
        event.preventDefault();
        const result = validateExportScope(draft);
        if ("scope" in result) {
          setError(undefined);
          onCapture(history ? "history" : "current", result.scope);
        } else {
          setError(result);
          requestAnimationFrame(() =>
            document.getElementById(fieldId(result.field))?.focus(),
          );
        }
      }}
    >
      <fieldset disabled={busy} className="flex w-full min-w-0 flex-col gap-3">
        <legend className="mb-2 font-medium">Capture scope</legend>
        <label>
          <input
            type="checkbox"
            checked={draft.tasksAndQuestionnaires}
            onChange={(event) =>
              change({ tasksAndQuestionnaires: event.target.checked })
            }
          />{" "}
          Include tasks and questionnaire responses
        </label>
        <label>
          <input
            type="checkbox"
            checked={draft.clinicalDocuments}
            onChange={(event) =>
              change({ clinicalDocuments: event.target.checked })
            }
          />{" "}
          Include clinical documents
        </label>
        <div className="flex flex-wrap items-center gap-2">
          <label htmlFor={fieldId("measurements")}>Measurement types</label>
          <select
            {...fieldProps("measurements")}
            className="bg-background text-foreground rounded border p-2"
            value={draft.measurements}
            onChange={(event) => {
              const value = event.target.value;
              if (value === "all" || value === "none" || value === "selected")
                change({ measurements: value });
            }}
          >
            <option value="all">All types</option>
            <option value="none">No measurements</option>
            <option value="selected">Selected types</option>
          </select>
        </div>
        {draft.measurements === "selected" && (
          <div className="flex flex-col items-start gap-2">
            <p id={fieldId("selectors-help")} className="text-sm">
              Use the exact profile URL and source token from the collection
              catalog. Leave the token blank to match all sources for that
              profile.
            </p>
            {draft.selectors.map((row, index) => (
              <fieldset
                key={row.id}
                className="w-full min-w-0 rounded border p-2"
              >
                <legend className="px-1 text-sm">
                  Measurement {index + 1}
                </legend>
                <div className="flex flex-wrap items-end gap-2">
                  <label className="min-w-48 flex-1">
                    Profile URL
                    <Input
                      {...fieldProps(
                        `profile-${row.id}`,
                        fieldId("selectors-help"),
                      )}
                      dir="ltr"
                      spellCheck={false}
                      value={row.profile}
                      onChange={(event) =>
                        change({
                          selectors: draft.selectors.map((item) =>
                            item.id === row.id ?
                              { ...item, profile: event.target.value }
                            : item,
                          ),
                        })
                      }
                    />
                  </label>
                  <label className="min-w-48 flex-1">
                    Source token (optional)
                    <Input
                      {...fieldProps(
                        `token-${row.id}`,
                        fieldId("selectors-help"),
                      )}
                      dir="ltr"
                      spellCheck={false}
                      value={row.token}
                      onChange={(event) =>
                        change({
                          selectors: draft.selectors.map((item) =>
                            item.id === row.id ?
                              { ...item, token: event.target.value }
                            : item,
                          ),
                        })
                      }
                    />
                  </label>
                  {draft.selectors.length > 1 && (
                    <Button
                      type="button"
                      variant="outline"
                      aria-label={`Remove measurement ${index + 1}`}
                      onClick={() => {
                        const surviving =
                          draft.selectors[index + 1] ??
                          draft.selectors[index - 1];
                        document
                          .getElementById(fieldId(`profile-${surviving.id}`))
                          ?.focus();
                        change({
                          selectors: draft.selectors.filter(
                            ({ id }) => id !== row.id,
                          ),
                        });
                      }}
                    >
                      Remove
                    </Button>
                  )}
                </div>
              </fieldset>
            ))}
            <Button
              type="button"
              variant="outline"
              disabled={draft.selectors.length >= maxMeasurementSelectors}
              onClick={() => {
                const id = nextSelectorRef.current++;
                change({
                  selectors: [
                    ...draft.selectors,
                    { id, profile: "", token: "" },
                  ],
                });
                requestAnimationFrame(() =>
                  document.getElementById(fieldId(`profile-${id}`))?.focus(),
                );
              }}
            >
              Add measurement type
            </Button>
          </div>
        )}
        <fieldset className="min-w-0">
          <legend className="font-medium">Time range (optional)</legend>
          <p id={fieldId("time-help")} className="mb-2 text-sm">
            Leave either bound blank for an open range. Use a timestamp with
            seconds and a time zone, such as{" "}
            <code dir="ltr">2026-12-01T09:30:00-08:00</code>.
          </p>
          <div className="grid gap-2 sm:grid-cols-2">
            <label>
              Start (inclusive)
              <Input
                {...fieldProps("start", fieldId("time-help"))}
                dir="ltr"
                spellCheck={false}
                value={draft.start}
                onChange={(event) => change({ start: event.target.value })}
              />
            </label>
            <label>
              End (exclusive)
              <Input
                {...fieldProps("end", fieldId("time-help"))}
                dir="ltr"
                spellCheck={false}
                value={draft.end}
                onChange={(event) => change({ end: event.target.value })}
              />
            </label>
          </div>
        </fieldset>
        <div>
          <label htmlFor={fieldId("subjects")}>
            Study subject IDs (optional)
          </label>
          <p id={fieldId("subjects-help")} className="mb-2 text-sm">
            Use one subject ID from this study’s export members per line. Leave
            blank to include all eligible participants.
          </p>
          <Textarea
            {...fieldProps("subjects", fieldId("subjects-help"))}
            disabled={draft.excludeAllSubjects}
            dir="ltr"
            spellCheck={false}
            rows={2}
            value={draft.subjects}
            onChange={(event) => change({ subjects: event.target.value })}
          />
        </div>
        <label>
          <input
            type="checkbox"
            checked={draft.excludeAllSubjects}
            onChange={(event) =>
              change({ excludeAllSubjects: event.target.checked })
            }
          />{" "}
          Exclude all study subjects
        </label>
        <label>
          <input
            type="checkbox"
            checked={history}
            onChange={(event) => setHistory(event.target.checked)}
          />{" "}
          Include superseded versions
        </label>
      </fieldset>
      {error && (
        <p id={fieldId("error")} role="alert">
          {error.message}
        </p>
      )}
      <Button type="submit" disabled={busy}>
        Capture membership
      </Button>
    </form>
  );
};
