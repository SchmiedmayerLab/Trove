// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import {
  Button,
  Input,
  Label,
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@schmiedmayerlab/grove-design-system";
import {
  type InfiniteData,
  useInfiniteQuery,
  useQueryClient,
} from "@tanstack/react-query";
import { type SubmitEvent, useId, useRef, useState } from "react";
import { ApiError } from "@/lib/api/client";
import {
  listPlatformInferenceCredentialAssignments,
  setPlatformInferenceCredentialAssignment,
} from "@/lib/api/generated/sdk.gen";
import type {
  PlatformInferenceCredentialAssignmentMetadata,
  PlatformInferenceCredentialMetadata,
} from "@/lib/api/generated/types.gen";
import {
  zListPlatformInferenceCredentialAssignmentsResponse,
  zSetPlatformInferenceCredentialAssignmentBody,
} from "@/lib/api/generated/zod.gen";
import {
  credentialAccessDenied,
  credentialAssignmentsKey,
  credentialPage,
  credentialPagination,
  credentialRequest,
  credentialWriteRequest,
  readCredentialMetadata,
  platformMetadata,
  type RunCredentialWrite,
} from "./platformCredentialApi";
import {
  defaultTeamsQueryKey,
  useDefaultTeamPage,
} from "./PlatformDefaultTeamEligibility";

const emptyCursors: Array<string | undefined> = [undefined];

export const PlatformCredentialAssignments = ({
  credential,
  session,
  busy,
  routeAvailable,
  defaultRevision,
  allowManualTeamId,
  rosterConflict,
  refreshDefault,
  refreshAssignmentRoster,
  run,
  denyAccess,
}: {
  credential: PlatformInferenceCredentialMetadata;
  session: AbortSignal;
  busy: boolean;
  routeAvailable: boolean;
  defaultRevision: string | undefined;
  allowManualTeamId: boolean;
  rosterConflict: number;
  refreshDefault: () => Promise<void>;
  refreshAssignmentRoster: () => Promise<void>;
  run: RunCredentialWrite;
  denyAccess: () => void;
}) => {
  const id = useId();
  const queryClient = useQueryClient();
  const queryKey = [...credentialAssignmentsKey, credential.id];
  const groupRef = useRef<HTMLInputElement>(null);
  const headingRef = useRef<HTMLHeadingElement>(null);
  const scope = `${defaultRevision ?? ""}:${rosterConflict}`;
  const [picker, setPicker] = useState<{
    scope: string;
    cursors: Array<string | undefined>;
    groupId?: string;
    validation?: string;
  }>({ scope, cursors: emptyCursors });
  if (picker.scope !== scope) setPicker({ scope, cursors: emptyCursors });
  const afterGroupId = picker.cursors.at(-1);
  const grantAttemptRef = useRef<{
    scope: string;
    assignment: PlatformInferenceCredentialAssignmentMetadata;
  }>(undefined);
  const roster = useDefaultTeamPage({
    defaultRevision,
    afterGroupId,
    session,
    onAccessDenied: denyAccess,
    refreshDefault,
  });
  const enterTeamId =
    allowManualTeamId ||
    (roster.isError && !credentialAccessDenied(roster.error));
  const assignments = useInfiniteQuery({
    ...credentialPagination,
    queryKey,
    queryFn: async ({ signal, pageParam }) => {
      const { data } = await readCredentialMetadata(
        listPlatformInferenceCredentialAssignments({
          ...credentialRequest(AbortSignal.any([session, signal])),
          path: { credentialId: credential.id },
          query: credentialPage(pageParam),
        }),
        denyAccess,
      );
      return platformMetadata(
        zListPlatformInferenceCredentialAssignmentsResponse,
        data,
      );
    },
  });

  const disabled = busy || assignments.isFetching || !assignments.isSuccess;
  const canUseAssignments = () => {
    const latest =
      queryClient.getQueryState<
        InfiniteData<PlatformInferenceCredentialAssignmentMetadata[]>
      >(queryKey);
    return (
      !disabled &&
      !session.aborted &&
      latest?.status === "success" &&
      latest.fetchStatus === "idle" &&
      !latest.isInvalidated &&
      latest.data === assignments.data
    );
  };
  const setAssignment = (
    {
      id: assignmentId,
      groupId,
    }: PlatformInferenceCredentialAssignmentMetadata,
    active: boolean,
    trigger: HTMLElement | null,
  ) => {
    if (!canUseAssignments()) return;
    run(
      (signal) => {
        // Move focus before the pending write disables the action.
        if (trigger?.ownerDocument.activeElement === trigger)
          headingRef.current?.focus();
        return setPlatformInferenceCredentialAssignment({
          ...credentialWriteRequest(signal),
          path: { credentialId: credential.id, assignmentId },
          body: { route: credential.route, groupId, active },
        });
      },
      {
        reviewed: active ? credential.route : undefined,
        success:
          active ? "Team assignment granted." : "Team assignment revoked.",
        onSuccess:
          active ?
            () => {
              grantAttemptRef.current = undefined;
              setPicker((current) => ({ ...current, groupId: undefined }));
              if (groupRef.current) groupRef.current.value = "";
            }
          : undefined,
        onFailure: (error) => {
          if (error instanceof ApiError && error.status === 409)
            void refreshAssignmentRoster();
          return false;
        },
      },
    );
  };
  const canUseRoster = () => {
    const current = queryClient.getQueryState([
      ...defaultTeamsQueryKey,
      defaultRevision,
      afterGroupId,
    ]);
    return (
      !!defaultRevision &&
      roster.isSuccess &&
      current?.status === "success" &&
      current.fetchStatus === "idle" &&
      !current.isInvalidated &&
      current.data === roster.data
    );
  };
  const rosterPage = canUseRoster() ? roster.data : undefined;
  const team = rosterPage?.teams.find(
    ({ groupId }) => groupId === picker.groupId,
  );
  const grant = (event: SubmitEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (!canUseAssignments() || !routeAvailable) return;
    if (!enterTeamId && (!team || !canUseRoster())) return;
    const groupId =
      enterTeamId ? (groupRef.current?.value.trim() ?? "") : team?.groupId;
    const parsed =
      zSetPlatformInferenceCredentialAssignmentBody.shape.groupId.safeParse(
        groupId,
      );
    if (!parsed.success) {
      setPicker({ ...picker, validation: "Enter a team ID in UUID format." });
      return;
    }
    setPicker({ ...picker, validation: undefined });
    const existing = rows.find(
      (assignment) =>
        assignment.groupId.toLowerCase() === parsed.data.toLowerCase(),
    );
    if (existing) {
      setPicker({
        ...picker,
        validation: "This team already has an assignment.",
      });
      return;
    }
    if (
      grantAttemptRef.current?.scope !== scope ||
      grantAttemptRef.current.assignment.groupId.toLowerCase() !==
        parsed.data.toLowerCase()
    ) {
      grantAttemptRef.current = {
        scope,
        assignment: { id: crypto.randomUUID(), groupId: parsed.data },
      };
    }
    const manualInput = groupRef.current;
    const focusedControl =
      manualInput?.ownerDocument.activeElement === manualInput ?
        manualInput
      : event.nativeEvent.submitter;
    setAssignment(grantAttemptRef.current.assignment, true, focusedControl);
  };

  const rows = assignments.data?.pages.flat() ?? [];
  const grantDisabled = disabled || !routeAvailable;
  const next = rosterPage?.nextAfterGroupId;

  return (
    <section aria-labelledby={id} className="grid gap-3 border-t pt-3">
      <h4 id={id} ref={headingRef} tabIndex={-1} className="font-medium">
        Team assignments
      </h4>
      {assignments.isError && (
        <div className="flex flex-wrap items-center gap-3">
          <p role="alert">Could not load team assignments.</p>
          <Button
            size="sm"
            variant="outline"
            className="text-text"
            disabled={busy || assignments.isFetching}
            onClick={() => void assignments.refetch()}
          >
            Retry
          </Button>
        </div>
      )}
      {assignments.isPending && <p role="status">Loading team assignments…</p>}
      {assignments.isSuccess && (
        <>
          {rows.length === 0 ?
            <p role="status">No team assignments.</p>
          : <ul className="grid gap-2" aria-label="Assigned teams">
              {rows.map((assignment) => (
                <li
                  key={assignment.id}
                  className="flex flex-wrap items-center justify-between gap-2"
                >
                  <bdi className="font-mono text-sm wrap-anywhere">
                    {assignment.groupId}
                  </bdi>
                  <Button
                    variant="outline"
                    className="text-text"
                    size="sm"
                    aria-label={`Revoke assignment for team ${assignment.groupId}`}
                    disabled={disabled}
                    onClick={(event) =>
                      setAssignment(assignment, false, event.currentTarget)
                    }
                  >
                    Revoke assignment
                  </Button>
                </li>
              ))}
            </ul>
          }
          {assignments.hasNextPage && (
            <Button
              size="sm"
              variant="outline"
              className="text-text justify-self-start"
              disabled={disabled}
              onClick={() => void assignments.fetchNextPage()}
            >
              {assignments.isFetchingNextPage ?
                "Loading…"
              : "Load more assignments"}
            </Button>
          )}
          <form className="grid gap-2" onSubmit={grant}>
            {enterTeamId && (
              <div className="grid gap-1.5">
                <Label htmlFor={`${id}-group`}>Team ID</Label>
                <Input
                  key={scope}
                  id={`${id}-group`}
                  ref={groupRef}
                  required
                  dir="ltr"
                  autoComplete="off"
                  spellCheck={false}
                  disabled={grantDisabled}
                />
              </div>
            )}
            {defaultRevision && !enterTeamId && (
              <div className="grid gap-2">
                <Label htmlFor={`${id}-group`}>Team</Label>
                <Select
                  value={team?.groupId ?? ""}
                  onValueChange={(groupId) =>
                    setPicker({ ...picker, groupId, validation: undefined })
                  }
                  disabled={grantDisabled || !rosterPage?.teams.length}
                >
                  <SelectTrigger
                    id={`${id}-group`}
                    className="w-full sm:max-w-sm"
                  >
                    {team ?
                      <bdi className="truncate">{team.name}</bdi>
                    : <SelectValue placeholder="Choose a team" />}
                  </SelectTrigger>
                  <SelectContent className="max-w-[calc(100vw-2rem)]">
                    {rosterPage?.teams.map((option) => (
                      <SelectItem key={option.groupId} value={option.groupId}>
                        <span className="grid min-w-0 gap-0.5 wrap-anywhere">
                          <span>
                            <bdi>{option.name}</bdi> (
                            {option.eligible ? "Eligible" : "Ineligible"})
                          </span>
                          <bdi className="text-text-secondary font-mono text-xs">
                            {option.groupId}
                          </bdi>
                        </span>
                      </SelectItem>
                    ))}
                  </SelectContent>
                </Select>
                {team && (
                  <p className="text-text-secondary text-sm wrap-anywhere">
                    Team ID <bdi className="font-mono">{team.groupId}</bdi>
                  </p>
                )}
                {roster.isFetching && (
                  <p role="status">Loading the team roster…</p>
                )}
                {rosterPage?.teams.length === 0 && (
                  <p role="status">No teams on this page.</p>
                )}
                {(picker.cursors.length > 1 || next !== undefined) && (
                  <div
                    className="flex flex-wrap items-center gap-2"
                    role="group"
                    aria-label="Team roster pages"
                  >
                    <Button
                      type="button"
                      size="sm"
                      variant="outline"
                      className="text-text"
                      disabled={grantDisabled || picker.cursors.length === 1}
                      onClick={() =>
                        setPicker({
                          scope,
                          cursors: picker.cursors.slice(0, -1),
                        })
                      }
                    >
                      Previous page
                    </Button>
                    <span className="text-sm" role="status">
                      Page {picker.cursors.length}
                    </span>
                    <Button
                      type="button"
                      size="sm"
                      variant="outline"
                      className="text-text"
                      disabled={grantDisabled || !next}
                      onClick={() => {
                        if (next && canUseRoster())
                          setPicker({
                            scope,
                            cursors: [...picker.cursors, next],
                          });
                      }}
                    >
                      Next page
                    </Button>
                  </div>
                )}
              </div>
            )}
            {roster.isError && (
              <div className="flex flex-wrap items-center gap-2">
                <p role="alert">Could not load the team roster.</p>
                <Button
                  type="button"
                  size="sm"
                  variant="outline"
                  className="text-text"
                  disabled={grantDisabled || roster.isFetching}
                  onClick={() => void roster.refetch()}
                >
                  Retry roster
                </Button>
              </div>
            )}
            {!routeAvailable && (
              <p className="text-sm">
                Granting requires a matching active reviewed route.
              </p>
            )}
            {picker.validation && <p role="alert">{picker.validation}</p>}
            <Button
              type="submit"
              size="sm"
              variant="outline"
              className="text-text justify-self-start"
              disabled={grantDisabled || (!enterTeamId && !team)}
            >
              Grant assignment
            </Button>
          </form>
        </>
      )}
    </section>
  );
};
