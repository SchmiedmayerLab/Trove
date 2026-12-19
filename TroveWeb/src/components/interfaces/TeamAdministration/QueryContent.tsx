//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { Skeleton } from "@schmiedmayerlab/grove-design-system";
import type { UseQueryResult } from "@tanstack/react-query";
import type { ReactNode } from "react";
import { teamProblemMessage } from "@/lib/teamAdministration";

interface QueryContentProps<T> {
  query: UseQueryResult<T[], unknown>;
  failure: string;
  empty: ReactNode;
  children: (data: T[]) => ReactNode;
}

/** A list read from the server, with its loading, refusal and empty states. */
export const QueryContent = <T,>({
  query,
  failure,
  empty,
  children,
}: QueryContentProps<T>): ReactNode => {
  if (query.isPending)
    return <Skeleton className="h-10 w-full" aria-busy="true" />;
  if (query.isError)
    return (
      <p role="alert" className="text-sm">
        {teamProblemMessage(query.error, failure)}
      </p>
    );
  if (query.data.length === 0)
    return <p className="text-text-secondary text-sm">{empty}</p>;
  return <>{children(query.data)}</>;
};
