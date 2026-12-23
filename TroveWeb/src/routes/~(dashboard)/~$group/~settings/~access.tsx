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
import { StudyAccess } from "@/components/interfaces/TeamAdministration/StudyAccess";
import { TeamPageShell } from "@/components/interfaces/TeamAdministration/TeamPageShell";
import { groupRetrieveQueryOptions } from "@/lib/queries/group";

const StudyAccessPage = () => {
  const { group } = Route.useParams();
  const team = useQuery(groupRetrieveQueryOptions({ groupId: group }));
  return (
    <TeamPageShell
      title="Study access"
      description={team.data?.name}
      back={{ to: "/$group", params: { group }, label: "Back to team" }}
    >
      {team.isPending && <Skeleton className="h-24 w-full" />}
      {team.data && <StudyAccess groupId={group} teamRole={team.data.role} />}
      {team.isError && <p role="alert">The team could not be loaded.</p>}
    </TeamPageShell>
  );
};

export const Route = createFileRoute("/(dashboard)/$group/settings/access")({
  component: StudyAccessPage,
  head: () => ({ meta: [{ title: "Study access | Trove" }] }),
});
