// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { renderToStaticMarkup } from "react-dom/server";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { SaveButton } from "@/components/ui/SaveButton";
import { useStudyReadOnly } from "@/lib/studyReadOnly";
import { StudyEditableView, StudyEditOnly } from "./StudyEditAccess";

const session = vi.hoisted(() => ({
  access: undefined as boolean | undefined,
}));
vi.mock("@tanstack/react-router", () => ({
  useParams: () => ({ group: "group", study: "study" }),
}));
vi.mock("@/lib/studyEditAccess", () => ({
  useStudyEditAccess: () => session.access,
}));

const ReadOnlyProbe = () => (
  <span>{useStudyReadOnly() ? "read-only" : "editable"}</span>
);

const page = () =>
  renderToStaticMarkup(
    <StudyEditableView>
      <ReadOnlyProbe />
      <input name="title" />
      <SaveButton />
    </StudyEditableView>,
  );

describe("study edit access in the dashboard", () => {
  beforeEach(() => {
    session.access = undefined;
  });
  it("shows an edit page with its save control to an editor", () => {
    session.access = true;
    const html = page();
    expect(html).toContain('name="title"');
    expect(html).toContain("Save");
    expect(html).not.toContain("<fieldset");
    expect(html).toContain("editable");
  });
  it("shows an edit page read-only without edit access", () => {
    session.access = false;
    const html = page();
    expect(html).toContain('<fieldset disabled=""');
    expect(html).toContain('name="title"');
    expect(html).not.toContain("Save");
    expect(html).toContain("You can read this page.");
    // Editors, hotkeys and the unsaved-changes blocker read this context.
    expect(html).toContain("read-only");
  });
  it("hides edit controls until access is known and without it", () => {
    const control = () =>
      renderToStaticMarkup(
        <StudyEditOnly>
          <button type="button">Add component</button>
        </StudyEditOnly>,
      );
    expect(control()).toBe("");
    session.access = false;
    expect(control()).toBe("");
    session.access = true;
    expect(control()).toContain("Add component");
  });
});
