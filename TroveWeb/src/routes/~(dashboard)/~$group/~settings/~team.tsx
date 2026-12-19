//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { useQuery } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { teamContent } from "@/components/interfaces/TeamAdministration/teamContent";
import { TeamPageShell } from "@/components/interfaces/TeamAdministration/TeamPageShell";
import { TeamSettingsForm } from "@/components/interfaces/TeamAdministration/TeamSettingsForm";
import { groupRetrieveQueryOptions } from "@/lib/queries/group";

const TeamSettingsPage = () => {
  const { group } = Route.useParams();
  const team = useQuery(groupRetrieveQueryOptions({ groupId: group }));
  return (
    <TeamPageShell
      title="Team settings"
      description={team.data?.name}
      back={{ to: "/$group", params: { group }, label: "Back to team" }}
    >
      {teamContent(team, (data) => (
        <TeamSettingsForm key={data.id} team={data} canRename={false} />
      ))}
    </TeamPageShell>
  );
};

export const Route = createFileRoute("/(dashboard)/$group/settings/team")({
  component: TeamSettingsPage,
  head: () => ({ meta: [{ title: "Team settings | Trove" }] }),
});
