//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { Textarea } from "@schmiedmayerlab/grove-design-system";
import { useId, useState } from "react";
import { languageLabel } from "@/lib/languageTags";
import type { JsonObject } from "@/lib/questionnaire/json";
import {
  fieldTranslation,
  isMissing,
  languageDirection,
  textFields,
  translationProgress,
  withFieldTranslation,
} from "@/lib/questionnaire/translations";
import { LanguageText } from "./fields";

interface TranslationTableProps {
  root: JsonObject;
  language: string;
  sourceLanguage: string | undefined;
  languages: string[];
  onChange: (root: JsonObject) => void;
}

/** Every displayed string next to its translation into the selected language. */
export const TranslationTable = ({
  root,
  language,
  sourceLanguage,
  languages,
  onChange,
}: TranslationTableProps) => {
  const filterId = useId();
  // The rows that lacked text when the filter was turned on stay while they are being translated.
  const [missingIds, setMissingIds] = useState<Set<string>>();
  const onlyMissing = missingIds !== undefined;
  const fields = textFields(root);
  const translations = languages.filter((tag) => tag !== sourceLanguage);

  if (sourceLanguage === undefined) {
    return (
      <p className="text-sm">
        Name the source language first: translations are stored next to the
        source text of Questionnaire.language.
      </p>
    );
  }

  const progress = translations.map((tag) => ({
    tag,
    ...translationProgress(root, fields, tag),
  }));

  const summary = (
    <ul className="grid gap-1 text-sm">
      {progress.map(({ tag, total, translated }) => (
        <li key={tag}>
          <span className="font-medium">{languageLabel(tag)}</span>:{" "}
          {translated} of {total} texts translated
          {translated === total ? ", complete" : ""}
        </li>
      ))}
    </ul>
  );

  if (language === sourceLanguage) {
    return (
      <div className="grid gap-3">
        <p className="text-sm">
          Choose a translation language above to edit its text next to the{" "}
          {sourceLanguage} source.
        </p>
        {translations.length > 0 ?
          summary
        : <p className="text-text-secondary text-sm">
            The questionnaire has no translations yet. Add a language above.
          </p>
        }
      </div>
    );
  }

  const shown =
    missingIds ? fields.filter((field) => missingIds.has(field.id)) : fields;
  const direction = languageDirection(language);
  const sourceDirection = languageDirection(sourceLanguage);

  return (
    <div className="grid gap-4">
      {summary}
      <div className="flex items-center gap-2 text-sm">
        <input
          id={filterId}
          type="checkbox"
          className="size-4"
          checked={onlyMissing}
          onChange={(event) =>
            setMissingIds(
              event.target.checked ?
                new Set(
                  fields
                    .filter((field) => isMissing(root, field, language))
                    .map((field) => field.id),
                )
              : undefined,
            )
          }
        />
        <label htmlFor={filterId}>
          Show only texts without {language} text
        </label>
      </div>
      {shown.length === 0 ?
        <p className="text-text-secondary text-sm">
          {onlyMissing ?
            `Every text has ${language} text.`
          : "The questionnaire has no texts yet."}
        </p>
      : <div className="grid text-sm">
          <div
            aria-hidden
            className="border-border-tertiary hidden gap-3 border-b pb-2 font-medium sm:grid sm:grid-cols-[1fr_2fr_2fr]"
          >
            <span>Element</span>
            <span>
              Source: {sourceLanguage && languageLabel(sourceLanguage)}
            </span>
            <span>{languageLabel(language)}</span>
          </div>
          <ul
            aria-label={`Texts in ${sourceLanguage} and ${language}`}
            className="grid"
          >
            {shown.map((field) => {
              const label =
                field.linkId ? `${field.linkId} ${field.label}` : field.label;
              const value = fieldTranslation(root, field, language) ?? "";
              const missing = isMissing(root, field, language);
              return (
                <li
                  key={field.id}
                  className="border-border-tertiary grid gap-2 border-b py-3 sm:grid-cols-[1fr_2fr_2fr] sm:gap-3"
                >
                  <span>
                    {field.linkId && (
                      <span className="block font-mono text-xs">
                        {field.linkId}
                      </span>
                    )}
                    <span className="text-text-secondary text-xs">
                      {field.label}
                    </span>
                  </span>
                  <span className="break-words">
                    <span className="text-text-secondary text-xs sm:hidden">
                      Source ({sourceLanguage}):{" "}
                    </span>
                    <LanguageText
                      language={sourceLanguage}
                      direction={sourceDirection}
                    >
                      {field.source}
                    </LanguageText>
                  </span>
                  <span className="grid gap-1">
                    <Textarea
                      aria-label={`${label} in ${language}`}
                      lang={language}
                      dir={direction}
                      rows={1}
                      className="min-h-0"
                      value={value}
                      onChange={(event) =>
                        onChange(
                          withFieldTranslation(
                            root,
                            field,
                            language,
                            event.target.value,
                          ),
                        )
                      }
                    />
                    {missing && (
                      <span className="text-text-secondary text-xs">
                        No {language} text
                      </span>
                    )}
                  </span>
                </li>
              );
            })}
          </ul>
        </div>
      }
    </div>
  );
};
