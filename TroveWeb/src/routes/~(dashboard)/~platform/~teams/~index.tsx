//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { useQuery } from "@tanstack/react-query";
import { createFileRoute, Link } from "@tanstack/react-router";
import { DynamicIcon, type IconName } from "lucide-react/dynamic";
import { PlatformTeamDialog } from "@/components/interfaces/TeamAdministration/PlatformTeamDialog";
import { QueryContent } from "@/components/interfaces/TeamAdministration/QueryContent";
import { TeamPageShell } from "@/components/interfaces/TeamAdministration/TeamPageShell";
import { Card, CardHeader } from "@/components/ui/Card";
import { platformTeamsQueryOptions } from "@/lib/queries/team";

const PlatformTeamsPage = () => {
  const teams = useQuery(platformTeamsQueryOptions());
  return (
    <TeamPageShell
      title="Platform teams"
      description="Platform administrators create and rename teams and manage the members and invitations of every team. This role gives no access to a team's studies or data."
      back={{ to: "/", label: "Trove" }}
    >
      <Card>
        <CardHeader
          title="Teams"
          description="A new team has no members. Invite its first administrator."
        >
          {/* The server refuses everyone without the platform role, which the list shows. */}
          {teams.isSuccess && <PlatformTeamDialog />}
        </CardHeader>
        <div className="p-(--card-padding)">
          <QueryContent
            query={teams}
            failure="The teams could not be loaded."
            empty="There are no teams yet."
          >
            {(data) => (
              <ul className="divide-border grid divide-y">
                {data.map((team) => (
                  <li key={team.id} className="flex items-center gap-3 py-3">
                    <DynamicIcon
                      name={team.icon as IconName}
                      aria-hidden="true"
                      className="size-4 shrink-0 opacity-80"
                    />
                    <Link
                      to="/platform/teams/$team"
                      params={{ team: team.id }}
                      className="text-text min-w-0 flex-1 rounded-sm text-sm wrap-anywhere underline-offset-4 hover:underline focus-visible:outline-2 focus-visible:outline-offset-2"
                      dir="auto"
                    >
                      {team.name}
                    </Link>
                  </li>
                ))}
              </ul>
            )}
          </QueryContent>
        </div>
      </Card>
    </TeamPageShell>
  );
};

export const Route = createFileRoute("/(dashboard)/platform/teams/")({
  component: PlatformTeamsPage,
  head: () => ({ meta: [{ title: "Platform teams | Trove" }] }),
});
