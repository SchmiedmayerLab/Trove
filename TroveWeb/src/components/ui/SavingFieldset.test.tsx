//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { use } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { IsSavingContext } from "@/utils/isSaving";
import { SavingFieldset } from "./SavingFieldset";

const Editor = () => <p>{use(IsSavingContext) ? "locked" : "editable"}</p>;

describe("SavingFieldset", () => {
  it("disables its controls and tells editors about the save", () => {
    const render = (isSaving: boolean) =>
      renderToStaticMarkup(
        <SavingFieldset isSaving={isSaving}>
          <Editor />
        </SavingFieldset>,
      );
    expect(render(true)).toMatch(/<fieldset[^>]* disabled=""/);
    expect(render(true)).toContain("locked");
    expect(render(false)).not.toMatch(/<fieldset[^>]* disabled=""/);
    expect(render(false)).toContain("editable");
  });
});
