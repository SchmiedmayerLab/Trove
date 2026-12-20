// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { renderToStaticMarkup } from "react-dom/server";
import { expect, it, vi } from "vitest";
import { InvitationCodesCard } from "./InvitationCodesCard";

const codes = vi.hoisted(() => [
  { id: "available-id", studyId: "study-id", code: "ABCD-2345", used: false },
  {
    id: "used-id",
    studyId: "study-id",
    code: "REDACTED-LEGACY-VALUE",
    used: true,
    enrollmentId: "enrollment-id",
  },
]);

vi.mock("@tanstack/react-query", () => ({
  useQuery: () => ({ data: codes, isLoading: false, isError: false }),
}));
vi.mock("@/lib/queries/invitationCode", () => ({
  invitationCodeListQueryOptions: () => ({}),
}));
vi.mock("./InvitationCodesCardRow", () => ({
  InvitationCodesCardRowActions: () => null,
}));
vi.mock("./NewInvitationCodeDialog", () => ({
  NewInvitationCodeDialog: () => null,
}));

it("shows available codes and redacts used codes even if a response includes the old value", () => {
  const markup = renderToStaticMarkup(
    <InvitationCodesCard studyId="study-id" />,
  );
  expect(markup).toContain("ABCD-2345");
  expect(markup).toContain("Redacted");
  expect(markup).toContain("Used");
  expect(markup).not.toContain("REDACTED-LEGACY-VALUE");
});
