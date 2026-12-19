// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import { DevelopmentPreviewNotice } from "./DevelopmentPreviewNotice";

describe("DevelopmentPreviewNotice", () => {
  it("renders nothing unless the deployment enables it", () => {
    expect(
      renderToStaticMarkup(<DevelopmentPreviewNotice enabled={false} />),
    ).toBe("");
  });

  it("marks the development preview as a labelled region with its full text", () => {
    const markup = renderToStaticMarkup(<DevelopmentPreviewNotice enabled />);
    expect(markup).toMatch(/^<section aria-label="Development preview"/);
    // It stays at the bottom edge wherever it is in reading order, also when Safari bounces the page end.
    expect(markup).toContain("fixed inset-x-0 bottom-0");
    expect(markup).toContain(
      '<strong class="font-semibold">Development preview.</strong> This instance is for testing, and its data may be reset at any time.',
    );
    // The icon is decoration; assistive technology reads the text.
    expect(markup).toMatch(/<svg[^>]*aria-hidden="true"/);
  });

  it("uses contrasting tokens of both appearances and no fixed text size", () => {
    const markup = renderToStaticMarkup(<DevelopmentPreviewNotice enabled />);
    expect(markup).toContain("bg-inverted text-inverted-foreground");
    expect(markup).not.toMatch(/text-\[\d+px\]|\bh-\d/);
  });

  it("uses no physical sides that would break right-to-left layout", () => {
    const markup = renderToStaticMarkup(
      <div dir="rtl">
        <DevelopmentPreviewNotice enabled />
      </div>,
    );
    expect(markup).toContain('<div dir="rtl"><section');
    expect(markup).not.toMatch(
      /\b(?:[mp][lr]|left|right|text-left|text-right|rounded-[lr]|border-[lr])-/,
    );
    expect(markup).not.toMatch(/\btext-(?:left|right)\b/);
  });
});
