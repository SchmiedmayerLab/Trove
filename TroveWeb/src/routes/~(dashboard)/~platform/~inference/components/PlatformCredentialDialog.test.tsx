// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { renderToStaticMarkup } from "react-dom/server";
import { expect, it, vi } from "vitest";
import { PlatformCredentialDialog } from "./PlatformCredentialDialog";

vi.mock("@/lib/env", () => ({
  env: { VITE_API_BASE_PATH: "https://api.example.test" },
}));
vi.mock("@schmiedmayerlab/grove-design-system", () => {
  const Children = ({ children }: { children?: unknown }) => children;
  return {
    Button: Children,
    Dialog: Children,
    DialogContent: Children,
    DialogDescription: Children,
    DialogFooter: Children,
    DialogHeader: Children,
    DialogTitle: Children,
    Input: Children,
    Label: Children,
  };
});

it("names the later credentials that a revocation also revokes", () => {
  const html = renderToStaticMarkup(
    <PlatformCredentialDialog
      action={{
        kind: "revoke",
        credential: {
          id: "credential",
          label: "Deployment provider key",
          route: {
            routeId: "gateway",
            routeGeneration: "1",
            evidenceSHA256: "0".repeat(64),
          },
          activeVersionId: "version",
          revoked: false,
        },
      }}
      registration={undefined}
      registrationError={undefined}
      register={vi.fn()}
      discardRegistration={vi.fn()}
      close={vi.fn()}
      restoreFocus={vi.fn()}
      routes={[]}
      routesLoading={false}
      routesFailed={false}
      session={new AbortController().signal}
      run={vi.fn()}
      saving={false}
      inventoryLoading={false}
      current
    />,
  );
  expect(html).toContain(
    "Later credentials that use the same carried key are revoked as well.",
  );
});
