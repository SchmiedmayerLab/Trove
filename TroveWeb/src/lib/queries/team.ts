//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import {
  queryOptions,
  useMutation,
  type UseMutationOptions,
  useQueryClient,
} from "@tanstack/react-query";
import { ApiError } from "../api/client";
import {
  createTeamInvitationMutation,
  createTeamMutation,
  grantStudyAccessMutation,
  listPlatformTeamsQueryKey,
  listStudyAccessGrantsQueryKey,
  listTeamInvitationsQueryKey,
  listTeamMembersQueryKey,
  removeTeamMemberMutation,
  revokeStudyAccessMutation,
  revokeTeamInvitationMutation,
  setTeamMemberRoleMutation,
  updateTeamMutation,
} from "../api/generated/@tanstack/react-query.gen";
import {
  listPlatformTeams,
  listStudyAccessGrants,
  listTeamInvitations,
  listTeamMembers,
} from "../api/generated/sdk.gen";
import type {
  GrantStudyAccessData,
  StudyGrant,
  Team,
  TeamInvitation,
  TeamMember,
} from "../api/generated/types.gen";
import { useInvalidateFn } from "./mutationCallbacks";

// Teams have tens of members, so each list reads every page; the server pages at 100 at most.
const pageLimit = 100;

export const teamMembersQueryOptions = ({ groupId }: { groupId: string }) =>
  queryOptions({
    queryKey: listTeamMembersQueryKey({ path: { groupId } }),
    queryFn: async ({ signal }) => {
      const members: TeamMember[] = [];
      let after: string | undefined;
      do {
        const { data } = await listTeamMembers({
          path: { groupId },
          query: { limit: pageLimit, ...(after && { after }) },
          signal,
          throwOnError: true,
        });
        members.push(...data.members);
        after = data.nextAfter;
      } while (after);
      return members;
    },
  });

export const pendingTeamInvitationsQueryOptions = ({
  groupId,
}: {
  groupId: string;
}) =>
  queryOptions({
    queryKey: listTeamInvitationsQueryKey({
      path: { groupId },
      query: { state: "pending" },
    }),
    queryFn: async ({ signal }) => {
      const invitations: TeamInvitation[] = [];
      let before: string | undefined;
      do {
        const { data } = await listTeamInvitations({
          path: { groupId },
          query: {
            state: "pending",
            limit: pageLimit,
            ...(before && { before }),
          },
          signal,
          throwOnError: true,
        });
        invitations.push(...data.items);
        before = data.nextBefore;
      } while (before);
      return invitations;
    },
  });

export const studyAccessGrantsQueryOptions = ({
  studyId,
}: {
  studyId: string;
}) =>
  queryOptions({
    queryKey: listStudyAccessGrantsQueryKey({ path: { studyId } }),
    queryFn: async ({ signal }) => {
      const { data } = await listStudyAccessGrants({
        path: { studyId },
        signal,
        throwOnError: true,
      });
      return data;
    },
  });

/** Send the reviewed PI state unchanged, even if a list refetch happened while the confirmation was open. */
export const studyGrantRequest = (
  studyId: string,
  membershipId: string,
  kind: StudyGrant,
  principalInvestigatorStateTag?: string,
): Omit<GrantStudyAccessData, "url"> => {
  const request = { path: { studyId }, body: { membershipId, kind } };
  if (kind !== "principal-investigator") return request;
  if (!principalInvestigatorStateTag)
    throw new Error("Load the current principal investigator state first.");
  return {
    ...request,
    headers: { "If-Match": principalInvestigatorStateTag },
  };
};

export const principalInvestigatorNeedsReview = (error: unknown) =>
  error instanceof ApiError && (error.status === 409 || error.status === 412);

/** Every team of the deployment, for platform administrators. */
export const platformTeamsQueryOptions = () =>
  queryOptions({
    queryKey: listPlatformTeamsQueryKey(),
    queryFn: async ({ signal }) => {
      const teams: Team[] = [];
      let afterGroupId: string | undefined;
      do {
        const { data } = await listPlatformTeams({
          query: { limit: pageLimit, ...(afterGroupId && { afterGroupId }) },
          signal,
          throwOnError: true,
        });
        teams.push(...data.teams);
        afterGroupId = data.nextAfterGroupId;
      } while (afterGroupId);
      return teams;
    },
  });

// Team administration mutations report a refusal next to the control that caused it, so they do not toast.
// Route guards read the caller's team list with a static stale time, which invalidation does not refetch, so a
// change that can alter it resets the list instead.
const teamMutationHook =
  <TData, TError, TVariables, TContext>(
    mutation: () => UseMutationOptions<TData, TError, TVariables, TContext>,
    {
      invalidate,
      resetTeamList = false,
    }: {
      invalidate: Parameters<typeof useInvalidateFn>;
      resetTeamList?: boolean;
    },
  ) =>
  () => {
    const queryClient = useQueryClient();
    const invalidateQueries = useInvalidateFn(...invalidate);
    return useMutation({
      ...mutation(),
      retry: false,
      onSuccess: async () => {
        await invalidateQueries();
        if (resetTeamList)
          await queryClient.resetQueries({ queryKey: [{ _id: "getGroups" }] });
      },
    });
  };

export const useUpdateTeamMutation = teamMutationHook(updateTeamMutation, {
  invalidate: ["getGroupsByGroupId", "listPlatformTeams"],
  resetTeamList: true,
});

// A demotion or removal also revokes invitations and study grants on the server.
export const useSetTeamMemberRoleMutation = teamMutationHook(
  setTeamMemberRoleMutation,
  {
    invalidate: [
      "listTeamMembers",
      "listTeamInvitations",
      "getGroupsByGroupId",
    ],
    resetTeamList: true,
  },
);

export const useRemoveTeamMemberMutation = teamMutationHook(
  removeTeamMemberMutation,
  {
    // Removing another member leaves the caller's role unchanged; removing oneself leaves the page.
    invalidate: [
      "listTeamMembers",
      "listTeamInvitations",
      "listStudyAccessGrants",
    ],
    resetTeamList: true,
  },
);

export const useCreateTeamInvitationMutation = teamMutationHook(
  createTeamInvitationMutation,
  { invalidate: ["listTeamInvitations"] },
);

export const useRevokeTeamInvitationMutation = teamMutationHook(
  revokeTeamInvitationMutation,
  { invalidate: ["listTeamInvitations"] },
);

export const useGrantStudyAccessMutation = teamMutationHook(
  grantStudyAccessMutation,
  { invalidate: ["listStudyAccessGrants", "getGroupsByGroupIdStudies"] },
);

export const useRevokeStudyAccessMutation = teamMutationHook(
  revokeStudyAccessMutation,
  { invalidate: ["listStudyAccessGrants", "getGroupsByGroupIdStudies"] },
);

export const useCreateTeamMutation = teamMutationHook(createTeamMutation, {
  invalidate: ["listPlatformTeams"],
});
