// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { Button } from "@schmiedmayerlab/grove-design-system";
import { useQuery } from "@tanstack/react-query";
import { NewStudyDialog } from "@/components/interfaces/NewStudyDialog";
import { groupRetrieveQueryOptions } from "@/lib/queries/group";

/** Team administrators create the team's studies; other members read who does. */
export const TeamStudyCreation = ({ groupId }: { groupId: string }) => {
  const { data: team } = useQuery(groupRetrieveQueryOptions({ groupId }));
  if (team?.id !== groupId) return null;
  return team.role === "admin" ?
      <NewStudyDialog groupId={groupId}>
        <Button>Create study</Button>
      </NewStudyDialog>
    : <p role="status">An administrator of the team creates its studies.</p>;
};
