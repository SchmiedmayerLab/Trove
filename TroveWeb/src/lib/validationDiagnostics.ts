// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import type {
  ValidationDiagnostic,
  ValidationStatus,
} from "./api/generated/types.gen";
import { jsonValueLocations } from "./questionnaire/json";

export const statusSummary: Record<ValidationStatus, string> = {
  valid: "Valid. No errors and no skipped checks were reported.",
  invalid: "Invalid. Resolve the errors before publishing.",
  incomplete:
    "Not fully checked. At least one check could not be evaluated, so validity is not established.",
  unavailable:
    "Not checked. The validator could not be reached; validate again later.",
};

export const questionnaireFindingEvent = "trove:questionnaire-finding";

export const severityLabel: Record<ValidationDiagnostic["severity"], string> = {
  error: "Error",
  warning: "Warning",
  information: "Information",
};

export const sourceLabel: Record<ValidationDiagnostic["source"], string> = {
  fhir: "FHIR Validator",
  grove: "Grove rules",
  trove: "Trove rules",
};

/** Resolves simple Questionnaire paths in the line-ending representation used by textareas. */
export const questionnaireDiagnosticLocations = (text: string) => {
  try {
    const locate = jsonValueLocations(text.replaceAll(/\r\n?/g, "\n"));
    return (path: string) => {
      const [resource, ...steps] = path.split(".");
      if (resource !== "Questionnaire") return undefined;
      const members: Array<string | number> = [];
      for (const step of steps) {
        const match = /^([A-Za-z_]\w*)(?:\[(\d+)\])?$/.exec(step);
        const member = match?.at(1);
        const index = match?.at(2);
        if (!member) return undefined;
        members.push(member);
        if (index !== undefined) members.push(Number(index));
      }
      return locate(members);
    };
  } catch {
    return undefined;
  }
};
