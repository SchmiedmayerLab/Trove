//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { Button } from "@schmiedmayerlab/grove-design-system";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { useId, useRef, useState } from "react";
import { Card, CardHeader } from "@/components/ui/Card";
import { ApiError } from "@/lib/api/client";
import type { TeamMember, TeamRole } from "@/lib/api/generated/types.gen";
import {
  teamMembersQueryOptions,
  useRemoveTeamMemberMutation,
  useSetTeamMemberRoleMutation,
} from "@/lib/queries/team";
import {
  isSignedInPerson,
  personDetail,
  personLabel,
  roleOptions,
  teamProblemMessage,
} from "@/lib/teamAdministration";
import { ConfirmActionDialog } from "./ConfirmActionDialog";
import { QueryContent } from "./QueryContent";

interface TeamMembersProps {
  groupId: string;
  teamName: string;
  /** The signed-in person, to ask before they demote or remove themselves. */
  own: { identity?: string; email?: string };
  /**
   * Called after the signed-in person removed themselves. A team administrator then loses this page; a platform
   * administrator keeps managing the team and passes nothing.
   */
  onSelfRemoved?: () => void;
}

type PendingChange =
  | { kind: "demote"; member: TeamMember }
  | { kind: "remove"; member: TeamMember };

/** The active members of a team with their roles, for administrators of the team and platform administrators. */
export const TeamMembers = ({
  groupId,
  teamName,
  own,
  onSelfRemoved,
}: TeamMembersProps) => {
  const members = useQuery(teamMembersQueryOptions({ groupId }));
  const setRole = useSetTeamMemberRoleMutation();
  const remove = useRemoveTeamMemberMutation();
  const queryClient = useQueryClient();
  const [status, setStatus] = useState("");
  const statusRef = useRef<HTMLParagraphElement>(null);
  const [rowError, setRowError] = useState<{ id: string; message: string }>();
  const [pending, setPending] = useState<PendingChange>();
  const [dialogError, setDialogError] = useState<string>();

  const changeRole = (member: TeamMember, role: TeamRole) => {
    setRowError(undefined);
    setStatus("");
    setRole.mutate(
      {
        path: { groupId, membershipId: member.id },
        headers: { "If-Match": member.stateTag },
        body: { role },
      },
      {
        onSuccess: (updated) => {
          setPending(undefined);
          setStatus(
            `${personLabel(updated.person)} is now ${updated.role === "admin" ? "an administrator" : "a member"}.`,
          );
        },
        onError: (error) => {
          if (error instanceof ApiError && error.status === 412) {
            setPending(undefined);
            setStatus("The membership changed. Review the current role.");
            void members.refetch();
            return;
          }
          const message = teamProblemMessage(
            error,
            "The role could not be changed.",
          );
          if (pending) setDialogError(message);
          else setRowError({ id: member.id, message });
        },
      },
    );
  };

  // The decision to leave is made before the request, and the request's promise settles also after this list
  // unmounts, so leaving does not depend on which callbacks still run.
  const removeMember = async (member: TeamMember) => {
    setStatus("");
    const leaving = isSignedInPerson(member.person, own);
    try {
      const removed = await remove.mutateAsync({
        path: { groupId, membershipId: member.id },
      });
      // The removal refreshed the member list. When the page could not tell that the person was the caller, for
      // example without an identity from sign-in, a refused list shows that the caller left.
      const refreshed = queryClient.getQueryState(
        teamMembersQueryOptions({ groupId }).queryKey,
      );
      const refused =
        refreshed?.error instanceof ApiError && refreshed.error.status === 403;
      if ((leaving || refused) && onSelfRemoved) {
        onSelfRemoved();
        return;
      }
      setPending(undefined);
      setStatus(`${personLabel(removed.person)} was removed from the team.`);
    } catch (error) {
      setDialogError(
        teamProblemMessage(error, "The member could not be removed."),
      );
    }
  };

  const openDialog = (change: PendingChange) => {
    setDialogError(undefined);
    setPending(change);
  };

  return (
    <Card>
      <CardHeader
        title="Members"
        description="Administrators manage the team's members, invitations and studies. A team keeps at least one administrator."
      />
      <div className="p-(--card-padding)">
        <QueryContent
          query={members}
          failure="The members could not be loaded."
          empty="The team has no members. Invite an administrator below."
        >
          {(data) => (
            <ul className="divide-border grid divide-y">
              {data.map((member) => (
                <MemberRow
                  key={member.id}
                  member={member}
                  busy={setRole.isPending || remove.isPending}
                  error={
                    rowError?.id === member.id ? rowError.message : undefined
                  }
                  onRoleChange={(role) => {
                    if (
                      role === "researcher" &&
                      member.role === "admin" &&
                      isSignedInPerson(member.person, own)
                    )
                      openDialog({ kind: "demote", member });
                    else changeRole(member, role);
                  }}
                  onRemove={() => openDialog({ kind: "remove", member })}
                />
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
        open={pending?.kind === "remove"}
        onOpenChange={(open) => !open && setPending(undefined)}
        title="Remove member"
        description={
          pending &&
          (isSignedInPerson(pending.member.person, own) ?
            `You lose access to ${teamName} and its studies. Your study access is revoked, and so are pending invitations that you created.`
          : `${personLabel(pending.member.person)} loses access to ${teamName} and its studies at their next request. Their study access is revoked, and so are pending invitations for them and those they created.`)
        }
        fallbackFocusRef={statusRef}
        confirmLabel="Remove"
        destructive
        isPending={remove.isPending}
        error={dialogError}
        onConfirm={() => {
          if (pending) void removeMember(pending.member);
        }}
      />
      <ConfirmActionDialog
        open={pending?.kind === "demote"}
        onOpenChange={(open) => !open && setPending(undefined)}
        title="Change your role"
        description={`You will no longer administer ${teamName}. Pending invitations that you created are revoked.`}
        fallbackFocusRef={statusRef}
        confirmLabel="Change to member"
        destructive
        isPending={setRole.isPending}
        error={dialogError}
        onConfirm={() => pending && changeRole(pending.member, "researcher")}
      />
    </Card>
  );
};

interface MemberRowProps {
  member: TeamMember;
  busy: boolean;
  error?: string;
  onRoleChange: (role: TeamRole) => void;
  onRemove: () => void;
}

const MemberRow = ({
  member,
  busy,
  error,
  onRoleChange,
  onRemove,
}: MemberRowProps) => {
  const id = useId();
  const name = personLabel(member.person);
  const detail = personDetail(member.person);
  return (
    <li className="flex flex-wrap items-center gap-x-4 gap-y-2 py-3">
      <div className="min-w-0 flex-1 basis-48">
        <div className="text-text text-sm wrap-anywhere" dir="auto">
          {name}
        </div>
        {detail && (
          <div className="text-text-tertiary text-sm wrap-anywhere" dir="auto">
            {detail}
          </div>
        )}
      </div>
      <label htmlFor={`${id}-role`} className="sr-only">
        Role of {name}
      </label>
      <select
        id={`${id}-role`}
        className="border-border bg-bg text-text rounded-md border px-3 py-2 text-sm"
        value={member.role}
        aria-disabled={busy}
        aria-describedby={error ? `${id}-error` : undefined}
        onChange={(event) => {
          // A disabled control would drop keyboard focus, so a pending change ignores input instead.
          if (!busy) onRoleChange(event.target.value as TeamRole);
        }}
      >
        {roleOptions.map((option) => (
          <option key={option.value} value={option.value}>
            {option.label}
          </option>
        ))}
      </select>
      <Button
        variant="outline"
        size="sm"
        aria-disabled={busy}
        aria-label={`Remove ${name}`}
        onClick={() => {
          if (!busy) onRemove();
        }}
      >
        Remove
      </Button>
      {error && (
        <p
          id={`${id}-error`}
          role="alert"
          className="text-text-critical basis-full text-sm"
        >
          {error}
        </p>
      )}
    </li>
  );
};
