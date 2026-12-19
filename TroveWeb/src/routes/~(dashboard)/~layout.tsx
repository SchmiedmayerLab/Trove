//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { createFileRoute, redirect } from "@tanstack/react-router";
import { getKeycloak } from "@/lib/auth/keycloak";
import { acceptPendingTeamInvitations } from "@/lib/teamInvitationAcceptance";

// This layout route ensures that the user is authenticated before accessing the dashboard,
// and accepts the user's pending team invitations before any route reads the team list.
export const Route = createFileRoute("/(dashboard)")({
  beforeLoad: async ({ location, context: { queryClient } }) => {
    const keycloak = getKeycloak();
    if (!keycloak.authenticated) {
      // User is not authenticated, redirect to the sign-in page.
      throw redirect({ to: "/sign-in", search: { redirect: location.href } });
    }
    await acceptPendingTeamInvitations(queryClient);
  },
});
