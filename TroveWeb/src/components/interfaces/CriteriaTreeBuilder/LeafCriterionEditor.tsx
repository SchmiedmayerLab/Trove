//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { Input } from "@schmiedmayerlab/grove-design-system";
import { useId } from "react";
import type { ParticipationCriterion } from "@/lib/api/generated/types.gen";
import { isLanguageCode, languageName, regionName } from "./codes";

interface CodeInputProps {
  value: string;
  onChange: (value: string) => void;
  /** The name of the code, or `undefined` if there is none. */
  name: string | undefined;
  /** Whether the value is a standard code, which can lack a name. */
  isCode: boolean;
  label: string;
  placeholder: string;
  hint: string;
}

/** A code field that names the code it reads, so an author sees a typing error before saving. */
const CodeInput = ({
  value,
  onChange,
  name,
  isCode,
  label,
  placeholder,
  hint,
}: CodeInputProps) => {
  const descriptionId = useId();
  // An empty field shows the hint without an error. The form's schema refuses to save it.
  const isInvalid = value !== "" && !isCode;
  return (
    <div className="flex w-40 shrink-0 flex-col gap-1">
      <Input
        type="text"
        value={value}
        onChange={(event) => onChange(event.target.value.trim())}
        placeholder={placeholder}
        aria-label={label}
        aria-invalid={isInvalid}
        aria-describedby={descriptionId}
      />
      <span
        id={descriptionId}
        className={
          isInvalid ?
            "text-text-critical text-xs"
          : "text-text-secondary text-xs"
        }
      >
        {name ?? hint}
      </span>
    </div>
  );
};

interface LeafCriterionEditorProps {
  criterion: ParticipationCriterion;
  onChange: (criterion: ParticipationCriterion) => void;
}

export const LeafCriterionEditor = ({
  criterion,
  onChange,
}: LeafCriterionEditorProps) => {
  switch (criterion.type) {
    case "ageAtLeast":
      return (
        <Input
          type="number"
          min={0}
          value={criterion.age}
          onChange={(event) =>
            onChange({
              ...criterion,
              age: Number(event.target.value),
            })
          }
          className="w-24"
          aria-label="Minimum age"
        />
      );
    case "isFromRegion":
      return (
        <CodeInput
          value={criterion.region}
          onChange={(region) => onChange({ ...criterion, region })}
          name={regionName(criterion.region)}
          isCode={regionName(criterion.region) !== undefined}
          label="Region code"
          placeholder="e.g. US"
          hint="Use a standard region code, such as US or GB."
        />
      );
    case "speaksLanguage":
      return (
        <CodeInput
          value={criterion.language}
          onChange={(language) => onChange({ ...criterion, language })}
          name={languageName(criterion.language)}
          isCode={isLanguageCode(criterion.language)}
          label="Language code"
          placeholder="e.g. en"
          hint="Use a standard language code without a region, such as en."
        />
      );
    default:
      return null;
  }
};
