//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { Button } from "@schmiedmayerlab/grove-design-system";
import {
  useIsMutating,
  useMutation,
  useQuery,
  useQueryClient,
} from "@tanstack/react-query";
import { useRef, useState } from "react";
import { ApiError } from "@/lib/api/client";
import {
  listPlatformInferenceDefaultTeams,
  setPlatformInferenceDefaultEligibility,
} from "@/lib/api/generated/sdk.gen";
import type {
  PlatformInferenceDefaultTeam,
  PlatformInferenceDefaultTeamPage,
} from "@/lib/api/generated/types.gen";
import { zListPlatformInferenceDefaultTeamsResponse } from "@/lib/api/generated/zod.gen";
import {
  platformInferenceRequest,
  platformMetadata,
  readCredentialMetadata,
} from "./platformCredentialApi";

export const defaultTeamsQueryKey = ["platformInferenceDefaultTeams"] as const;

export const useDefaultTeamPage = ({
  defaultRevision,
  afterGroupId,
  session,
  onAccessDenied,
  refreshDefault,
}: {
  defaultRevision: string | undefined;
  afterGroupId: string | undefined;
  session: AbortSignal;
  onAccessDenied: () => void;
  refreshDefault: () => Promise<void>;
}) =>
  useQuery({
    enabled: defaultRevision !== undefined,
    queryKey: [...defaultTeamsQueryKey, defaultRevision, afterGroupId],
    queryFn: async ({ signal }) => {
      if (!defaultRevision)
        throw new Error("Missing platform default revision");
      try {
        const { data } = await readCredentialMetadata(
          listPlatformInferenceDefaultTeams({
            ...platformInferenceRequest,
            query: { defaultRevision, afterGroupId },
            signal: AbortSignal.any([signal, session]),
          }),
          onAccessDenied,
        );
        const metadata = platformMetadata(
          zListPlatformInferenceDefaultTeamsResponse,
          data,
        );
        if (metadata.defaultRevision !== defaultRevision)
          throw new Error("Unexpected platform default revision");
        return metadata;
      } catch (error) {
        if (!signal.aborted && !session.aborted) {
          if (error instanceof ApiError && error.status === 409)
            void refreshDefault();
        }
        throw error;
      }
    },
    gcTime: 0,
    networkMode: "always",
    retry: false,
    refetchOnMount: "always",
  });

export const PlatformDefaultTeamEligibility = ({
  defaultRevision,
  session,
  disabled,
  isCurrentDefault,
  refreshDefault,
  onAccessDenied,
  onWrite,
}: {
  defaultRevision: string;
  session: AbortSignal;
  disabled: boolean;
  isCurrentDefault: () => boolean;
  refreshDefault: () => Promise<void>;
  onAccessDenied: () => void;
  onWrite: () => void;
}) => {
  const queryClient = useQueryClient();
  const headingRef = useRef<HTMLHeadingElement>(null);
  const [cursors, setCursors] = useState<Array<string | undefined>>([
    undefined,
  ]);
  const afterGroupId = cursors.at(-1);
  const revisionKey = [...defaultTeamsQueryKey, defaultRevision];
  const queryKey = [...revisionKey, afterGroupId];
  const mutationKey = ["setPlatformInferenceDefaultEligibility"] as const;
  const mutationFilter = { mutationKey, exact: true };
  const saving = useIsMutating(mutationFilter) > 0;
  const isCurrentSession = () => !session.aborted;
  const checkAccess = (error: unknown) => {
    if (
      !session.aborted &&
      error instanceof ApiError &&
      (error.status === 401 || error.status === 403)
    )
      onAccessDenied();
  };

  const page = useDefaultTeamPage({
    defaultRevision,
    afterGroupId,
    session,
    onAccessDenied,
    refreshDefault,
  });

  const save = useMutation({
    mutationKey,
    gcTime: 0,
    mutationFn: async (team: PlatformInferenceDefaultTeam) => {
      try {
        const { response } = await setPlatformInferenceDefaultEligibility({
          ...platformInferenceRequest,
          path: { groupId: team.groupId },
          body: {
            expectedRevision: defaultRevision,
            expectedGrantSequence: team.grantSequence,
            eligible: !team.eligible,
          },
          signal: session,
          parseAs: "stream",
        });
        void response.body?.cancel().catch(() => undefined);
      } catch (error) {
        checkAccess(error);
        throw error;
      }
    },
    networkMode: "always",
    retry: false,
    onSettled: async (_data, error) => {
      if (
        !isCurrentSession() ||
        (error instanceof ApiError &&
          (error.status === 401 || error.status === 403))
      )
        return;
      const affected = { queryKey: revisionKey };
      // Discard any reads started before the write outcome was known.
      await queryClient.cancelQueries(affected);
      if (session.aborted) return;
      if (error instanceof ApiError && error.status === 409) {
        await Promise.all([
          queryClient.resetQueries(affected),
          refreshDefault(),
        ]);
      } else {
        await queryClient.invalidateQueries(affected);
      }
    },
  });

  const canUsePage = () => {
    const latest =
      queryClient.getQueryState<PlatformInferenceDefaultTeamPage>(queryKey);
    return (
      !disabled &&
      !session.aborted &&
      isCurrentDefault() &&
      !queryClient.isMutating(mutationFilter) &&
      latest?.status === "success" &&
      latest.fetchStatus === "idle" &&
      !latest.isInvalidated &&
      latest.data === page.data
    );
  };

  const busy = page.isFetching || saving;
  const teams = page.isSuccess ? page.data.teams : undefined;
  const next = page.isSuccess ? page.data.nextAfterGroupId : undefined;
  let announcement = "";
  if (saving) announcement = "Updating team eligibility…";
  else if (busy || page.isPending) announcement = "Loading team eligibility…";
  else if (teams)
    announcement =
      teams.length ?
        `Page ${cursors.length} loaded.`
      : "No teams on this page.";
  const saveFailed =
    save.isError &&
    !(
      save.error instanceof ApiError &&
      [401, 403, 409].includes(save.error.status)
    );

  return (
    <section
      aria-labelledby="platform-default-team-eligibility"
      className="grid gap-3"
    >
      <h3
        id="platform-default-team-eligibility"
        className="font-medium"
        ref={headingRef}
        tabIndex={-1}
      >
        Team eligibility
      </h3>
      {saveFailed && (
        <p role="alert">Unable to confirm the team eligibility change.</p>
      )}
      {page.isError && (
        <div className="flex flex-wrap items-center gap-3">
          {!(page.error instanceof ApiError && page.error.status === 409) && (
            <p role="alert">Unable to load team eligibility.</p>
          )}
          <Button
            variant="outline"
            className="text-text"
            size="sm"
            disabled={disabled || busy}
            onClick={() => {
              if (!session.aborted && isCurrentDefault()) void page.refetch();
            }}
          >
            Retry
          </Button>
        </div>
      )}
      <p role="status" className={teams?.length ? "sr-only" : undefined}>
        {announcement}
      </p>
      {!!teams?.length && (
        <ul role="list" aria-label="Teams" className="divide-y">
          {teams.map((team) => {
            const action =
              team.eligible ? "Revoke eligibility" : "Grant eligibility";
            return (
              <li
                key={team.groupId}
                className="flex flex-wrap items-center justify-between gap-3 py-3"
              >
                <div className="min-w-0 wrap-anywhere">
                  <p>
                    <bdi>{team.name}</bdi>
                  </p>
                  <p className="text-text-secondary text-sm">
                    {team.eligible ? "Eligible" : "Ineligible"}
                  </p>
                </div>
                <Button
                  variant="outline"
                  size="sm"
                  aria-label={`${action} for ${team.name}`}
                  aria-disabled={disabled || busy}
                  className="text-text aria-disabled:opacity-50"
                  onClick={() => {
                    if (!canUsePage()) return;
                    onWrite();
                    save.mutate(team);
                  }}
                >
                  {action}
                </Button>
              </li>
            );
          })}
        </ul>
      )}
      {(cursors.length > 1 || next !== undefined) && (
        <div
          className="flex flex-wrap gap-3"
          role="group"
          aria-label="Team pages"
        >
          <Button
            variant="outline"
            className="text-text"
            size="sm"
            disabled={disabled || saving || cursors.length === 1}
            onClick={() => {
              if (
                !session.aborted &&
                isCurrentDefault() &&
                !queryClient.isMutating(mutationFilter)
              ) {
                headingRef.current?.focus();
                setCursors(cursors.slice(0, -1));
              }
            }}
          >
            Previous page
          </Button>
          <Button
            variant="outline"
            className="text-text"
            size="sm"
            disabled={disabled || busy || next === undefined}
            onClick={() => {
              if (next !== undefined && canUsePage()) {
                headingRef.current?.focus();
                setCursors([...cursors, next]);
              }
            }}
          >
            Next page
          </Button>
        </div>
      )}
    </section>
  );
};
