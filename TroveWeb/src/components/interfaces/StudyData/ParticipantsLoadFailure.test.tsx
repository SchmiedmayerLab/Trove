// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it, vi } from "vitest";
import { ApiError } from "@/lib/api/client";
import { ParticipantsLoadFailure } from "./ParticipantsLoadFailure";

vi.mock("@/lib/env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

const markup = (error: unknown) =>
  renderToStaticMarkup(
    <ParticipantsLoadFailure
      subject="Participant status"
      error={error}
      onRetry={() => undefined}
    />,
  );

const failure = (status: number) =>
  new ApiError({
    title: "sensitive-title",
    status,
    detail: "sensitive-detail",
  });

describe("ParticipantsLoadFailure", () => {
  it.each([401, 403])("offers no retry after HTTP %s", (status) => {
    const html = markup(failure(status));
    expect(html).toContain('role="alert"');
    expect(html).not.toContain("Retry");
  });

  it.each([
    [429, "Too many requests"],
    [503, "temporarily unavailable"],
    [500, "could not be loaded"],
  ])("explains HTTP %s and offers a retry", (status, text) => {
    const html = markup(failure(status));
    expect(html).toContain(text);
    expect(html).toContain("Retry");
    expect(html).not.toContain("sensitive");
  });
});
