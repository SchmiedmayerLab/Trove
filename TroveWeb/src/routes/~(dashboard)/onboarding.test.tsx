// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it, vi } from "vitest";
import { OnboardingInstructions } from "./~onboarding";

vi.mock("@/lib/env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));

describe("onboarding without a team", () => {
  it("names the identity a team administrator invites", () => {
    const markup = renderToStaticMarkup(
      <OnboardingInstructions
        acceptance={{ identity: "jdoe", identityKind: "account" }}
      />,
    );
    expect(markup).toContain("Ask an administrator of your team to invite you");
    expect(markup).toContain(
      'the account name <strong class="font-medium" dir="auto">jdoe</strong>',
    );
  });

  it("says what to do when the sign-in carries no identity", () => {
    const markup = renderToStaticMarkup(
      <OnboardingInstructions acceptance={{ identityKind: "email" }} />,
    );
    expect(markup).toContain("ask the operator of this deployment");
  });

  it("names no identity and blames no configuration when the check failed or has not run", () => {
    expect(renderToStaticMarkup(<OnboardingInstructions />)).toBe(
      "<p>Ask an administrator of your team to invite you.</p>",
    );
  });

  it("does not mention identity service groups", () => {
    const markup = renderToStaticMarkup(
      <OnboardingInstructions
        acceptance={{ identity: "jane@example.com", identityKind: "email" }}
      />,
    );
    expect(markup).not.toMatch(/group|keycloak/i);
  });
});
