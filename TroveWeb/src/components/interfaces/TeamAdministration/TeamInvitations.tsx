//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { Button } from "@schmiedmayerlab/grove-design-system";
import { useQuery } from "@tanstack/react-query";
import { useRef, useState } from "react";
import { Card, CardHeader } from "@/components/ui/Card";
import type { TeamInvitation } from "@/lib/api/generated/types.gen";
import {
  pendingTeamInvitationsQueryOptions,
  useRevokeTeamInvitationMutation,
} from "@/lib/queries/team";
import { teamInvitationPolicyQueryOptions } from "@/lib/queries/teamInvitation";
import {
  formatDateTime,
  roleLabels,
  teamProblemMessage,
} from "@/lib/teamAdministration";
import { ConfirmActionDialog } from "./ConfirmActionDialog";
import { QueryContent } from "./QueryContent";
import { TeamInvitationDialog } from "./TeamInvitationDialog";

interface TeamInvitationsProps {
  groupId: string;
  teamName: string;
}

/** The pending invitations of a team, with the form to invite another person. */
export const TeamInvitations = ({
  groupId,
  teamName,
}: TeamInvitationsProps) => {
  const invitations = useQuery(pendingTeamInvitationsQueryOptions({ groupId }));
  // Read ahead, so the invitation form opens with the policy that names its identity field.
  useQuery(teamInvitationPolicyQueryOptions());
  const revoke = useRevokeTeamInvitationMutation();
  const [revoking, setRevoking] = useState<TeamInvitation>();
  const [error, setError] = useState<string>();
  const [status, setStatus] = useState("");
  const statusRef = useRef<HTMLParagraphElement>(null);

  return (
    <Card>
      <CardHeader
        title="Pending invitations"
        description="An invitation is accepted when the invited person signs in before it expires."
      >
        <TeamInvitationDialog groupId={groupId} teamName={teamName} />
      </CardHeader>
      <div className="p-(--card-padding)">
        <QueryContent
          query={invitations}
          failure="The invitations could not be loaded."
          empty="No pending invitations."
        >
          {(data) => (
            <ul className="divide-border grid divide-y">
              {data.map((invitation) => (
                <li
                  key={invitation.id}
                  className="flex flex-wrap items-center gap-x-4 gap-y-2 py-3"
                >
                  <div className="min-w-0 flex-1 basis-48">
                    <div className="text-text text-sm wrap-anywhere" dir="auto">
                      {invitation.identity}
                    </div>
                    <div className="text-text-tertiary text-sm">
                      {roleLabels[invitation.role]}, expires{" "}
                      <time dateTime={invitation.expiresAt}>
                        {formatDateTime(invitation.expiresAt)}
                      </time>
                    </div>
                  </div>
                  <Button
                    variant="outline"
                    size="sm"
                    aria-label={`Revoke the invitation for ${invitation.identity}`}
                    onClick={() => {
                      setError(undefined);
                      setRevoking(invitation);
                    }}
                  >
                    Revoke
                  </Button>
                </li>
              ))}
            </ul>
          )}
        </QueryContent>
        <p
          ref={statusRef}
          role="status"
          tabIndex={-1}
          className="text-text-secondary min-h-5 text-sm"
        >
          {status}
        </p>
      </div>
      <ConfirmActionDialog
        open={!!revoking}
        onOpenChange={(open) => !open && setRevoking(undefined)}
        title="Revoke invitation"
        description={
          revoking &&
          `${revoking.identity} can no longer join ${teamName} with this invitation.`
        }
        fallbackFocusRef={statusRef}
        confirmLabel="Revoke"
        destructive
        isPending={revoke.isPending}
        error={error}
        onConfirm={() => {
          if (!revoking) return;
          setStatus("");
          revoke.mutate(
            { path: { groupId, invitationId: revoking.id } },
            {
              onSuccess: (revoked) => {
                setRevoking(undefined);
                setStatus(
                  `The invitation for ${revoked.identity} was revoked.`,
                );
              },
              onError: (failure) =>
                setError(
                  teamProblemMessage(
                    failure,
                    "The invitation could not be revoked.",
                  ),
                ),
            },
          );
        }}
      />
    </Card>
  );
};
