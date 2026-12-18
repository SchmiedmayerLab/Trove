// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { describe, expect, it, vi } from "vitest";
import type { StudyGrant } from "@/lib/api/generated/types.gen";
import { canEditStudy } from "./studyEditAccess";

vi.mock("@/lib/queries/group", () => ({}));
vi.mock("@/lib/queries/study", () => ({}));

const study = (grants: StudyGrant[]) => ({ id: "study", grants });

describe("study edit access", () => {
  it("follows the administrator role and the editing grants", () => {
    const researcher = { id: "team", role: "researcher" as const };
    expect(
      canEditStudy({ ...researcher, role: "admin" }, study([]), "team"),
    ).toBe(true);
    expect(canEditStudy(researcher, study(["study-editor"]), "team")).toBe(
      true,
    );
    expect(
      canEditStudy(researcher, study(["principal-investigator"]), "team"),
    ).toBe(true);
    expect(
      canEditStudy(
        researcher,
        study(["data-reader", "data-exporter", "audit-reader"]),
        "team",
      ),
    ).toBe(false);
  });
  it("needs the study in the caller's team", () => {
    const admin = { id: "team", role: "admin" as const };
    expect(canEditStudy(admin, undefined, "team")).toBe(false);
    expect(canEditStudy(admin, study([]), "other")).toBe(false);
    expect(canEditStudy(undefined, study(["study-editor"]), "team")).toBe(
      false,
    );
  });
});
