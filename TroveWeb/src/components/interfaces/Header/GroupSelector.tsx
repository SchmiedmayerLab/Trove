//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { Skeleton } from "@schmiedmayerlab/grove-design-system";
import { useQuery } from "@tanstack/react-query";
import { useParams } from "@tanstack/react-router";
import type { IconName } from "lucide-react/dynamic";
import { groupListQueryOptions } from "@/lib/queries/group";
import { studyListQueryOptions } from "@/lib/queries/study";
import {
  HeaderSelector,
  HeaderSelectorMenuItem,
  HeaderSelectorMenuLabel,
} from "./HeaderSelector";
import { HeaderSelectorSkeleton } from "./HeaderSelectorSkeleton";

export const GroupSelector = () => {
  const params = useParams({ strict: false });
  const { data: groups } = useQuery(groupListQueryOptions());
  const selectedGroup = groups?.find((group) => group.id === params.group);
  const { data: studies } = useQuery({
    ...studyListQueryOptions({ groupId: params.group ?? "" }),
    enabled: !!params.group,
  });
  const isAdmin = selectedGroup?.role === "admin";
  // A study's principal investigator manages its access without administering the team.
  const managesStudyAccess =
    isAdmin ||
    !!studies?.some((study) => study.grants.includes("principal-investigator"));

  if (!params.group) {
    return null;
  }

  if (!groups) {
    return <HeaderSelectorSkeleton hasIcon />;
  }

  const title = selectedGroup?.name ?? (
    <Skeleton className="bg-fill-tertiary h-4 w-20 rounded-sm" />
  );

  return (
    <HeaderSelector
      selectedItem={{
        title,
        icon: selectedGroup?.icon as IconName | undefined,
      }}
    >
      {selectedGroup && isAdmin && (
        <>
          <HeaderSelectorMenuItem
            icon="users"
            linkOptions={{
              to: "/$group/settings/members",
              preload: false,
              params: { group: selectedGroup.id },
            }}
          >
            Team members
          </HeaderSelectorMenuItem>
          <HeaderSelectorMenuItem
            icon="settings-2"
            linkOptions={{
              to: "/$group/settings/team",
              preload: false,
              params: { group: selectedGroup.id },
            }}
          >
            Team settings
          </HeaderSelectorMenuItem>
        </>
      )}
      {selectedGroup && managesStudyAccess && (
        <HeaderSelectorMenuItem
          icon="key-round"
          linkOptions={{
            to: "/$group/settings/access",
            preload: false,
            params: { group: selectedGroup.id },
          }}
        >
          Study access
        </HeaderSelectorMenuItem>
      )}
      {selectedGroup && isAdmin && (
        <HeaderSelectorMenuItem
          icon="settings"
          linkOptions={{
            to: "/$group/settings/inference",
            preload: false,
            params: { group: selectedGroup.id },
          }}
        >
          Team inference settings
        </HeaderSelectorMenuItem>
      )}
      <HeaderSelectorMenuLabel>Groups</HeaderSelectorMenuLabel>
      {groups.map((group) => (
        <HeaderSelectorMenuItem
          key={group.id}
          icon={group.icon as IconName}
          linkOptions={{
            to: "/$group",
            params: {
              group: group.id,
            },
          }}
        >
          {group.name}
        </HeaderSelectorMenuItem>
      ))}
    </HeaderSelector>
  );
};
