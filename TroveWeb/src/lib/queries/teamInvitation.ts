//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import {
  getTeamInvitationPolicyOptions,
  listTeamInvitationCandidatesOptions,
  lookUpTeamInvitationIdentityOptions,
} from "../api/generated/@tanstack/react-query.gen";

export const teamInvitationPolicyQueryOptions = () =>
  getTeamInvitationPolicyOptions();

/** People who signed in before and, with a directory, people in the directory who match the query. */
export const teamInvitationCandidatesQueryOptions = ({
  groupId,
  query,
}: {
  groupId: string;
  query: string;
}) =>
  listTeamInvitationCandidatesOptions({ path: { groupId }, query: { query } });

/** Whether the deployment's directory knows the identity. */
export const teamInvitationIdentityQueryOptions = ({
  groupId,
  identity,
}: {
  groupId: string;
  identity: string;
}) =>
  lookUpTeamInvitationIdentityOptions({
    path: { groupId },
    query: { identity },
  });
