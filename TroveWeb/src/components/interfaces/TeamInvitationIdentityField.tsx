//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { Input } from "@schmiedmayerlab/grove-design-system";
import { useQuery } from "@tanstack/react-query";
import { CircleCheck, TriangleAlert } from "lucide-react";
import { type ComponentProps, useId, useState } from "react";
import { useDebounceValue } from "usehooks-ts";
import { ApiError } from "@/lib/api/client";
import type {
  Person,
  TeamInvitationIdentity,
} from "@/lib/api/generated/types.gen";
import {
  type DirectoryCheck,
  candidateLabel,
  candidateQuery,
  directorySearchNote,
  directoryCheckMessage,
  highlightAfterKey,
  invitationIdentity,
  searchDelayMilliseconds,
  suggestionLines,
} from "@/lib/invitationIdentity";
import {
  teamInvitationCandidatesQueryOptions,
  teamInvitationIdentityQueryOptions,
  teamInvitationPolicyQueryOptions,
} from "@/lib/queries/teamInvitation";
import { cn } from "@/utils/cn";

interface TeamInvitationIdentityFieldProps extends Omit<
  ComponentProps<"input">,
  "value" | "onChange"
> {
  groupId: string;
  value: string;
  onChange: (value: string) => void;
}

/**
 * The identity of a team invitation, with suggestions while the administrator types: people who signed in before and,
 * when the deployment has a directory, people in the directory. With a directory, the field checks the entered
 * identity once it is committed and marks one that the directory does not know. The mark is advice; the invitation is
 * still matched at sign-in.
 */
export const TeamInvitationIdentityField = ({
  groupId,
  value,
  onChange,
  className,
  onBlur,
  ...props
}: TeamInvitationIdentityFieldProps) => {
  const listId = useId();
  const statusId = useId();
  const [open, setOpen] = useState(false);
  const [highlighted, setHighlighted] = useState<number>();
  const [committed, setCommitted] = useState<string>();
  const [query] = useDebounceValue(
    candidateQuery(value),
    searchDelayMilliseconds,
  );

  const policy = useQuery(teamInvitationPolicyQueryOptions());
  const candidates = useQuery({
    ...teamInvitationCandidatesQueryOptions({ groupId, query: query ?? "" }),
    enabled: open && query !== undefined,
    placeholderData: (previous) => previous,
    staleTime: 30_000,
  });
  const people =
    open && query !== undefined ? (candidates.data?.people ?? []) : [];
  const directory = policy.data?.directory === true;
  const check = useQuery({
    ...teamInvitationIdentityQueryOptions({
      groupId,
      identity: committed ?? "",
    }),
    enabled: directory && committed !== undefined,
    staleTime: 60_000,
    retry: false,
  });
  const directoryCheck = checkOf(
    directory &&
      committed !== undefined &&
      committed === invitationIdentity(value),
    check,
  );

  const select = (person: Person) => {
    const identity = person.identity ?? "";
    onChange(identity);
    setCommitted(invitationIdentity(identity));
    setOpen(false);
    setHighlighted(undefined);
  };

  const optionId = (index: number) => `${listId}-${index}`;
  const expanded = open && people.length > 0;
  const searchNote =
    open ? directorySearchNote(candidates.data?.directory) : undefined;
  // A highlight from an earlier list that is longer than the current one points at no option.
  const active =
    expanded && highlighted !== undefined && highlighted < people.length ?
      highlighted
    : undefined;
  const describedBy =
    [props["aria-describedby"], directoryCheck ? statusId : undefined]
      .filter(Boolean)
      .join(" ") || undefined;

  return (
    <div className="relative flex flex-col gap-1.5">
      <Input
        {...props}
        role="combobox"
        aria-autocomplete="list"
        aria-expanded={expanded}
        aria-controls={listId}
        aria-activedescendant={
          active === undefined ? undefined : optionId(active)
        }
        aria-describedby={describedBy}
        autoComplete="off"
        spellCheck={false}
        className={className}
        value={value}
        onChange={(event) => {
          onChange(event.target.value);
          setOpen(true);
          setHighlighted(undefined);
        }}
        onFocus={() => setOpen(true)}
        onBlur={(event) => {
          setOpen(false);
          setCommitted(invitationIdentity(value));
          onBlur?.(event);
        }}
        onKeyDown={(event) => {
          if (event.key === "Escape" && open) {
            event.preventDefault();
            setOpen(false);
            return;
          }
          if (event.key === "Enter" && active !== undefined) {
            event.preventDefault();
            select(people[active]);
            return;
          }
          const next = highlightAfterKey(event.key, active, people.length);
          if (next !== undefined) {
            event.preventDefault();
            setOpen(true);
            setHighlighted(next);
          }
        }}
      />
      <ul
        id={listId}
        role="listbox"
        aria-label="Suggested people"
        hidden={!expanded}
        className="bg-popover text-popover-foreground border-border-secondary absolute top-full z-50 mt-1 max-h-72 w-full overflow-y-auto rounded-md border p-1 shadow-md"
      >
        {people.map((person, index) => {
          const lines = suggestionLines(person);
          return (
            <li
              key={person.identity}
              id={optionId(index)}
              role="option"
              aria-selected={index === active}
              aria-label={candidateLabel(person)}
              className={cn(
                "flex cursor-default flex-col rounded-sm px-2 py-1.5 text-sm",
                index === active && "bg-accent text-accent-foreground",
              )}
              // Keep the focus in the input so that the selection does not count as leaving the field.
              onMouseDown={(event) => event.preventDefault()}
              onClick={() => select(person)}
              onMouseEnter={() => setHighlighted(index)}
            >
              <span className="font-medium">{lines.primary}</span>
              {lines.detail && (
                <span className="text-text-secondary break-all">
                  {lines.detail}
                </span>
              )}
            </li>
          );
        })}
      </ul>
      <p
        aria-live="polite"
        className={cn("text-text-secondary text-sm", !searchNote && "sr-only")}
      >
        {searchNote ?? ""}
      </p>
      <DirectoryCheckStatus id={statusId} check={directoryCheck} />
    </div>
  );
};

/** The directory's answer for the committed identity, or undefined when the field shows none. */
export const checkOf = (
  shown: boolean,
  check: { isPending: boolean; data?: TeamInvitationIdentity; error: unknown },
): DirectoryCheck | undefined => {
  if (!shown) return undefined;
  if (check.isPending) return { state: "checking" };
  if (check.data === undefined) {
    const error = check.error;
    if (error instanceof ApiError && error.status === 400) {
      return { state: "refused", reason: error.detail ?? error.message };
    }
    if (error instanceof ApiError && error.status === 429) {
      return { state: "limited" };
    }
    return { state: "unavailable" };
  }
  return check.data.known ?
      { state: "known", person: check.data.person }
    : { state: "unknown" };
};

/**
 * The directory's answer for the entered identity, announced politely when it changes. An identity that the directory
 * does not know is marked with a warning; without an answer the region stays empty.
 */
export const DirectoryCheckStatus = ({
  id,
  check,
}: {
  id: string;
  check: DirectoryCheck | undefined;
}) => (
  <p
    id={id}
    aria-live="polite"
    className={cn(
      "flex items-start gap-1.5 text-sm",
      check?.state === "unknown" || check?.state === "refused" ?
        "text-text-critical"
      : "text-text-secondary",
      !check && "sr-only",
    )}
  >
    {check?.state === "known" && (
      <CircleCheck aria-hidden className="mt-0.5 size-4 shrink-0" />
    )}
    {(check?.state === "unknown" || check?.state === "refused") && (
      <TriangleAlert aria-hidden className="mt-0.5 size-4 shrink-0" />
    )}
    {check ? directoryCheckMessage(check) : ""}
  </p>
);
