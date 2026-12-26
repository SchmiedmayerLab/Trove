//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import {
  Button,
  Dialog,
  DialogClose,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
  DialogTrigger,
  Label,
  RadioGroup,
  Skeleton,
} from "@schmiedmayerlab/grove-design-system";
import { useQuery } from "@tanstack/react-query";
import { type SubmitEvent, useEffect, useId, useRef, useState } from "react";
import { TeamInvitationIdentityField } from "@/components/interfaces/TeamInvitationIdentityField";
import type { TeamInvitation, TeamRole } from "@/lib/api/generated/types.gen";
import { useCreateTeamInvitationMutation } from "@/lib/queries/team";
import { teamInvitationPolicyQueryOptions } from "@/lib/queries/teamInvitation";
import {
  identityLabel,
  invitationExpiry,
  invitationExpiryOptions,
  invitationIdentityProblem,
  invitationMessage,
  roleOptions,
  teamProblemMessage,
} from "@/lib/teamAdministration";

interface TeamInvitationDialogProps {
  groupId: string;
  teamName: string;
}

/** Invites a person to a team with a role and shows the text that the administrator passes on. */
export const TeamInvitationDialog = ({
  groupId,
  teamName,
}: TeamInvitationDialogProps) => {
  const [open, setOpen] = useState(false);
  return (
    <Dialog open={open} onOpenChange={setOpen}>
      <DialogTrigger asChild>
        <Button size="sm" variant="outline">
          Invite
        </Button>
      </DialogTrigger>
      <DialogContent
        className="max-h-[calc(100dvh-2rem)] max-w-md overflow-y-auto wrap-anywhere"
        onEscapeKeyDown={(event) => {
          // The dialog sees Escape first; with the suggestion list open, Escape closes only the list, which the
          // identity field does, and a second Escape closes the dialog.
          if (document.activeElement?.getAttribute("aria-expanded") === "true")
            event.preventDefault();
        }}
      >
        {/* Mounting the form with the dialog starts each invitation empty. */}
        {open && <InvitationForm groupId={groupId} teamName={teamName} />}
      </DialogContent>
    </Dialog>
  );
};

const InvitationForm = ({ groupId, teamName }: TeamInvitationDialogProps) => {
  const id = useId();
  const policy = useQuery(teamInvitationPolicyQueryOptions());
  const create = useCreateTeamInvitationMutation();
  const [identity, setIdentity] = useState("");
  const [role, setRole] = useState<TeamRole>("researcher");
  const [days, setDays] = useState<number>(14);
  const [problem, setProblem] = useState<string>();
  const [created, setCreated] = useState<TeamInvitation>();
  const [copyStatus, setCopyStatus] = useState("");
  const messageRef = useRef<HTMLParagraphElement>(null);
  const identityRef = useRef<HTMLInputElement>(null);

  // On a first open the form appears after the policy, when the dialog has already placed focus.
  useEffect(() => {
    if (policy.isSuccess) identityRef.current?.focus();
  }, [policy.isSuccess]);

  // The form is replaced, so focus moves to the text to pass on, which assistive technology then reads.
  useEffect(() => {
    if (created) messageRef.current?.focus();
  }, [created]);

  if (created) {
    const message = invitationMessage({
      origin: window.location.origin,
      identity: created.identity,
      identityKind: created.identityKind,
      teamName,
      role: created.role,
      expiresAt: created.expiresAt,
    });
    return (
      <>
        <DialogHeader>
          <DialogTitle>Invitation created</DialogTitle>
          <DialogDescription>
            Trove sends no email. Pass this text on to the person you invited.
          </DialogDescription>
        </DialogHeader>
        <p
          ref={messageRef}
          tabIndex={-1}
          className="bg-bg-secondary text-text mt-4 rounded-md border p-3 text-sm"
        >
          {message}
        </p>
        <p role="status" className="text-text-secondary min-h-5 pt-2 text-sm">
          {copyStatus}
        </p>
        <DialogFooter>
          <Button
            variant="outline"
            size="sm"
            onClick={() => {
              const element = messageRef.current;
              if (!element) return;
              // The clipboard API exists only in secure contexts; elsewhere the text is selected for copying.
              const selectText = () => {
                const range = document.createRange();
                range.selectNodeContents(element);
                window.getSelection()?.removeAllRanges();
                window.getSelection()?.addRange(range);
                element.focus();
              };
              if (!window.isSecureContext || !("clipboard" in navigator)) {
                selectText();
                setCopyStatus(
                  "The text is selected. Copy it with your keyboard.",
                );
                return;
              }
              navigator.clipboard.writeText(message).then(
                () => setCopyStatus("Copied."),
                () => {
                  selectText();
                  setCopyStatus(
                    "Copying failed. The text is selected instead.",
                  );
                },
              );
            }}
          >
            Copy text
          </Button>
          <DialogClose asChild>
            <Button size="sm">Done</Button>
          </DialogClose>
        </DialogFooter>
      </>
    );
  }

  // The label names the identity kind of the deployment, so the form waits for the policy.
  if (policy.isPending)
    return (
      <div className="grid gap-3" aria-busy="true">
        <DialogHeader>
          <DialogTitle>Invite to {teamName}</DialogTitle>
          <DialogDescription>
            Loading the invitation settings.
          </DialogDescription>
        </DialogHeader>
        <Skeleton className="h-10 w-full" />
      </div>
    );
  if (policy.isError)
    return (
      <>
        <DialogHeader>
          <DialogTitle>Invite to {teamName}</DialogTitle>
          <DialogDescription>
            Invitations are not available right now.
          </DialogDescription>
        </DialogHeader>
        <p role="alert" className="pt-4 text-sm">
          {teamProblemMessage(
            policy.error,
            "The invitation settings could not be loaded.",
          )}
        </p>
      </>
    );
  const label = identityLabel(policy.data.identityKind);
  const submit = (event: SubmitEvent<HTMLFormElement>) => {
    event.preventDefault();
    const localProblem = invitationIdentityProblem(identity, policy.data);
    setProblem(localProblem);
    if (localProblem) return;
    const expiresAt = invitationExpiry(days);
    create.mutate(
      {
        path: { groupId },
        body: {
          identity: identity.trim(),
          role,
          ...(expiresAt && { expiresAt }),
        },
      },
      {
        onSuccess: setCreated,
        onError: (error) =>
          setProblem(
            teamProblemMessage(error, "The invitation could not be created."),
          ),
      },
    );
  };

  return (
    <form onSubmit={submit} noValidate>
      <DialogHeader>
        <DialogTitle>Invite to {teamName}</DialogTitle>
        <DialogDescription>
          The person joins the team when they next sign in with this{" "}
          {label.toLowerCase()}.
        </DialogDescription>
      </DialogHeader>
      <div className="grid gap-5 pt-4">
        <div className="grid gap-1.5">
          <Label htmlFor={`${id}-identity`}>{label}</Label>
          <TeamInvitationIdentityField
            ref={identityRef}
            id={`${id}-identity`}
            groupId={groupId}
            value={identity}
            onChange={setIdentity}
            required
            aria-invalid={!!problem}
            aria-describedby={problem ? `${id}-problem` : undefined}
          />
          {problem && (
            <p
              id={`${id}-problem`}
              role="alert"
              className="text-text-critical text-sm"
            >
              {problem}
            </p>
          )}
        </div>
        <fieldset className="grid gap-1.5">
          <legend className="pb-1.5 text-sm">Role</legend>
          <RadioGroup
            direction="row"
            options={roleOptions}
            value={role}
            onChange={setRole}
          />
        </fieldset>
        <div className="grid gap-1.5">
          <Label htmlFor={`${id}-expiry`}>Expires after</Label>
          <select
            id={`${id}-expiry`}
            className="border-border bg-bg text-text rounded-md border px-3 py-2 text-sm"
            value={days}
            onChange={(event) => setDays(Number(event.target.value))}
          >
            {invitationExpiryOptions.map((option) => (
              <option key={option} value={option}>
                {option} days
              </option>
            ))}
          </select>
        </div>
      </div>
      <DialogFooter>
        <DialogClose asChild>
          <Button variant="outline" size="sm">
            Cancel
          </Button>
        </DialogClose>
        <Button type="submit" size="sm" isPending={create.isPending}>
          Invite
        </Button>
      </DialogFooter>
    </form>
  );
};
