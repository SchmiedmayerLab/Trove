//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { Skeleton } from "@schmiedmayerlab/grove-design-system";
import { useQuery } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import type { ReactNode } from "react";
import { TeamInvitations } from "@/components/interfaces/TeamAdministration/TeamInvitations";
import { TeamMembers } from "@/components/interfaces/TeamAdministration/TeamMembers";
import { TeamPageShell } from "@/components/interfaces/TeamAdministration/TeamPageShell";
import { TeamSettingsForm } from "@/components/interfaces/TeamAdministration/TeamSettingsForm";
import { useAuth } from "@/lib/auth/AuthProvider";
import { platformTeamsQueryOptions } from "@/lib/queries/team";
import { teamProblemMessage } from "@/lib/teamAdministration";
import { useTeamInvitationAcceptance } from "@/lib/teamInvitationAcceptance";

const PlatformTeamPage = () => {
  const { team: teamId } = Route.useParams();
  const teams = useQuery(platformTeamsQueryOptions());
  const acceptance = useTeamInvitationAcceptance();
  const { user } = useAuth();
  const team = teams.data?.find(
    (item) => item.id.toLowerCase() === teamId.toLowerCase(),
  );

  const content = (): ReactNode => {
    if (teams.isPending) return <Skeleton className="h-24 w-full" />;
    if (teams.isError)
      return (
        <p role="alert">
          {teamProblemMessage(teams.error, "The team could not be loaded.")}
        </p>
      );
    if (!team) return <p role="alert">This team does not exist.</p>;
    return (
      <>
        <TeamSettingsForm key={team.id} team={team} canRename />
        <TeamMembers
          groupId={team.id}
          teamName={team.name}
          own={{ identity: acceptance.data?.identity, email: user?.email }}
        />
        <TeamInvitations groupId={team.id} teamName={team.name} />
      </>
    );
  };

  return (
    <TeamPageShell
      title={team?.name ?? "Team"}
      description="Platform administration gives no access to the team's studies or data."
      back={{ to: "/platform/teams", label: "Platform teams" }}
    >
      {content()}
    </TeamPageShell>
  );
};

export const Route = createFileRoute("/(dashboard)/platform/teams/$team")({
  component: PlatformTeamPage,
  head: () => ({ meta: [{ title: "Platform team | Trove" }] }),
});
