// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { useState } from "react";
import { createRoot } from "react-dom/client";
import { apiSessionSignal } from "@/lib/api/client";
import { TeamInferenceSelection } from "@/routes/~(dashboard)/~$group/~settings/components/TeamInferenceSelection";
import { PlatformCredentialSettings } from "@/routes/~(dashboard)/~platform/~inference/components/PlatformCredentialSettings";

const groupId = "41fb8aea-302b-4657-9cb2-100000000001";
const connectionId = "41fb8aea-302b-4657-9cb2-100000000002";
const route = {
  routeId: "fixture",
  routeGeneration: "4",
  evidenceSHA256: "a".repeat(64),
  model: "Fixture",
};
const apiSession = apiSessionSignal();
const queryClient = new QueryClient();
const refreshRoutes = () => Promise.resolve();
// The spec reads the query and mutation caches to check that no key was kept.
Object.assign(window, { fixtureQueryClient: queryClient });

const TeamKey = () => {
  const [saving, setSaving] = useState(false);
  const [session] = useState(() => new AbortController());
  return (
    <TeamInferenceSelection
      groupId={groupId}
      connectionId={connectionId}
      route={route}
      apiSession={apiSession}
      session={session.signal}
      onDenied={() => undefined}
      saving={saving}
      setSaving={setSaving}
      checkingRoutes={false}
      canSubmit={() => true}
      refreshRoutes={refreshRoutes}
    />
  );
};

const PlatformKey = () => (
  <PlatformCredentialSettings
    session={apiSession}
    onAccessDenied={() => undefined}
    rosterConflict={0}
    onRosterConflict={() => undefined}
  />
);

createRoot(document.body).render(
  <QueryClientProvider client={queryClient}>
    {location.pathname.endsWith("/platform") ?
      <PlatformKey />
    : <TeamKey />}
  </QueryClientProvider>,
);
