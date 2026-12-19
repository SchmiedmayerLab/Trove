//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { Skeleton } from "@schmiedmayerlab/grove-design-system";
import type { UseQueryResult } from "@tanstack/react-query";
import { type ReactNode, useEffect, useRef } from "react";
import type { GroupResponse } from "@/lib/api/generated/types.gen";

/**
 * The content of a team administration page for an administrator of the team. The server refuses everyone else;
 * this explains the refusal instead of showing controls that would fail.
 */
export const teamContent = (
  team: UseQueryResult<GroupResponse, unknown>,
  render: (team: GroupResponse) => ReactNode,
): ReactNode => {
  if (team.isPending) return <Skeleton className="h-24 w-full" />;
  if (team.isError) return <p role="alert">The team could not be loaded.</p>;
  if (team.data.role !== "admin") return <AdminOnlyNotice />;
  return <>{render(team.data)}</>;
};

/**
 * Replaces the controls when the caller is not an administrator, also right after demoting themselves. Focus then
 * belonged to a control that is gone, so the notice takes it.
 */
const AdminOnlyNotice = () => {
  const ref = useRef<HTMLParagraphElement>(null);
  useEffect(() => {
    if (document.activeElement === document.body) ref.current?.focus();
  }, []);
  return (
    <p ref={ref} role="alert" tabIndex={-1}>
      Only administrators of the team manage it here.
    </p>
  );
};
