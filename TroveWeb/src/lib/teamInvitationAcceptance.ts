//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { toast } from "@schmiedmayerlab/grove-design-system";
import {
  CancelledError,
  type QueryClient,
  queryOptions,
  useQuery,
} from "@tanstack/react-query";
import { acceptTeamInvitations } from "./api/generated/sdk.gen";
import type {
  GroupResponse,
  TeamInvitationAcceptance,
} from "./api/generated/types.gen";
import { groupListQueryOptions } from "./queries/group";

// The query cache is cleared when the session changes, so a cached acceptance belongs to the current session.
export const teamInvitationAcceptanceQueryOptions = () =>
  queryOptions({
    queryKey: ["teamInvitationAcceptance"] as const,
    queryFn: async ({ signal }) => {
      const { data } = await acceptTeamInvitations({
        signal,
        throwOnError: true,
      });
      return data;
    },
    staleTime: Infinity,
    gcTime: Infinity,
    retry: false,
  });

/**
 * The acceptance of this session, read without sending it. Only `acceptPendingTeamInvitations` sends the request;
 * an observer that fetched would repeat it after a failure on mount and focus, without refreshing the team list.
 */
export const teamInvitationAcceptanceReadOptions = () => ({
  ...teamInvitationAcceptanceQueryOptions(),
  enabled: false,
});

export const useTeamInvitationAcceptance = () =>
  useQuery(teamInvitationAcceptanceReadOptions());

/** The sentence that confirms the teams an acceptance joined, with their names where the team list has them. */
export const acceptanceMessage = (
  accepted: TeamInvitationAcceptance["accepted"],
  groups: readonly GroupResponse[],
) => {
  const joined = accepted.map(({ groupId, role }) => {
    const name = groups.find((group) => group.id === groupId)?.name ?? "a team";
    return `${name} as ${role === "admin" ? "an administrator" : "a member"}`;
  });
  return `You joined ${new Intl.ListFormat("en").format(joined)}.`;
};

// The query cache is cleared when the session ends, which cancels a request in flight.
const isCancellation = (error: unknown) =>
  error instanceof CancelledError ||
  (error instanceof DOMException && error.name === "AbortError");

/**
 * Accepts the caller's pending team invitations once per session and refreshes the team list when any were
 * accepted. A failure does not block the dashboard: it is reported, and onboarding can check again.
 * `force` checks again in the same session and leaves reporting a failure to the caller.
 */
export const acceptPendingTeamInvitations = async (
  queryClient: QueryClient,
  { force = false }: { force?: boolean } = {},
): Promise<TeamInvitationAcceptance | undefined> => {
  const options = teamInvitationAcceptanceQueryOptions();
  const state = queryClient.getQueryState(options.queryKey);
  if (!force && state?.status === "error" && state.fetchStatus === "idle")
    return undefined;
  try {
    const acceptance = await queryClient.query({
      ...options,
      ...(force && { staleTime: 0 }),
    });
    if (acceptance.accepted.length > 0 && acceptance !== state?.data) {
      // Route guards read the team list with a static stale time, which invalidation does not refetch.
      await queryClient.resetQueries({ queryKey: [{ _id: "getGroups" }] });
      const groups = await queryClient
        .query(groupListQueryOptions())
        .catch(() => []);
      // Concurrent route loads share one acceptance; the toast ID shows its result once.
      toast.success(acceptanceMessage(acceptance.accepted, groups), {
        id: "team-invitations-accepted",
        duration: 10_000,
      });
    }
    return acceptance;
  } catch (error) {
    if (isCancellation(error)) throw error;
    // A check on request reports its outcome where it was requested.
    if (force) return undefined;
    toast.error("Pending team invitations could not be accepted.", {
      id: "team-invitations-failed",
      description: "Reload the page to try again.",
      duration: 10_000,
    });
    return undefined;
  }
};
