//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { useQuery, useQueryClient } from "@tanstack/react-query";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { teamContent } from "@/components/interfaces/TeamAdministration/teamContent";
import { TeamInvitations } from "@/components/interfaces/TeamAdministration/TeamInvitations";
import { TeamMembers } from "@/components/interfaces/TeamAdministration/TeamMembers";
import { TeamPageShell } from "@/components/interfaces/TeamAdministration/TeamPageShell";
import { useAuth } from "@/lib/auth/AuthProvider";
import { groupRetrieveQueryOptions } from "@/lib/queries/group";
import { useTeamInvitationAcceptance } from "@/lib/teamInvitationAcceptance";

const TeamMembersPage = () => {
  const { group } = Route.useParams();
  const team = useQuery(groupRetrieveQueryOptions({ groupId: group }));
  const acceptance = useTeamInvitationAcceptance();
  const { user } = useAuth();
  const navigate = useNavigate();
  const queryClient = useQueryClient();
  // Without the membership the team's pages are refused. The start route reads the team list, which the removal
  // reset, and opens what is left; the refused team is then dropped from the cache instead of read again.
  const leaveTeam = async () => {
    await navigate({ to: "/" });
    queryClient.removeQueries({
      queryKey: groupRetrieveQueryOptions({ groupId: group }).queryKey,
    });
  };
  return (
    <TeamPageShell
      title="Team members"
      description={team.data?.name}
      back={{ to: "/$group", params: { group }, label: "Back to team" }}
    >
      {teamContent(team, (data) => (
        <>
          <TeamMembers
            groupId={group}
            teamName={data.name}
            own={{ identity: acceptance.data?.identity, email: user?.email }}
            onSelfRemoved={() => void leaveTeam()}
          />
          <TeamInvitations groupId={group} teamName={data.name} />
        </>
      ))}
    </TeamPageShell>
  );
};

export const Route = createFileRoute("/(dashboard)/$group/settings/members")({
  component: TeamMembersPage,
  head: () => ({ meta: [{ title: "Team members | Trove" }] }),
});
