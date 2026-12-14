// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { describe, expect, it } from "vitest";
import { questionnaireDiagnosticLocations } from "./validationDiagnostics";

const text = JSON.stringify(
  {
    resourceType: "Questionnaire",
    status: "draft",
    item: [
      { linkId: "repeated", text: "First" },
      { linkId: "group", item: [{ linkId: "repeated", text: 'Say "hi"' }] },
    ],
  },
  null,
  2,
);

describe("questionnaire diagnostic locations", () => {
  it("locates root fields and exact occurrences with duplicate linkIds", () => {
    const locate = questionnaireDiagnosticLocations(text);
    expect(locate?.("Questionnaire.status")).toEqual([
      text.indexOf('"draft"'),
      text.indexOf('"draft"') + 7,
    ]);
    const range = locate?.("Questionnaire.item[1].item[0].text");
    expect(range).toEqual([
      text.indexOf(JSON.stringify('Say "hi"')),
      text.indexOf(JSON.stringify('Say "hi"')) + 12,
    ]);
    expect(locate?.("Questionnaire.item[0].text")).toEqual([
      text.indexOf('"First"'),
      text.indexOf('"First"') + 7,
    ]);
  });

  it("returns textarea offsets for CRLF and CR input", () => {
    const location = questionnaireDiagnosticLocations(
      text.replaceAll("\n", "\r\n"),
    );
    const range = location?.("Questionnaire.item[1].item[0].linkId");
    expect(range).toEqual([
      text.lastIndexOf('"repeated"'),
      text.lastIndexOf('"repeated"') + 10,
    ]);
    expect(
      questionnaireDiagnosticLocations(text.replaceAll("\n", "\r"))?.(
        "Questionnaire.item[1].item[0].linkId",
      ),
    ).toEqual(range);
  });

  it("rejects ambiguous, unsupported, absent and malformed paths", () => {
    const locate = questionnaireDiagnosticLocations(text);
    expect(locate?.("Questionnaire.item[7]")).toBeUndefined();
    expect(
      locate?.("Questionnaire.item.where(linkId='repeated')"),
    ).toBeUndefined();
    expect(locate?.("QuestionnaireResponse.item[0]")).toBeUndefined();
    expect(
      questionnaireDiagnosticLocations('{"status":"active","status":"draft"}'),
    ).toBeUndefined();
    expect(questionnaireDiagnosticLocations("{")).toBeUndefined();
  });
});
