//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { toast } from "@schmiedmayerlab/grove-design-system";
import { QueryCache, QueryClient } from "@tanstack/react-query";
import { ApiError } from "./api/client";

const isUnauthorized = (error: unknown) =>
  error instanceof ApiError && error.status === 401;

// A refusal is final: retrying 401 or 403 cannot succeed and only delays the error state.
const isRefused = (error: unknown) =>
  error instanceof ApiError && [401, 403].includes(error.status);

export const retryQuery = (count: number, error: unknown) =>
  !isRefused(error) && count < 3;

export const queryClient = new QueryClient({
  defaultOptions: {
    queries: {
      retry: retryQuery,
    },
  },
  queryCache: new QueryCache({
    onError: (error) => {
      if (isUnauthorized(error)) {
        // Handle unauthorized errors globally by showing a toast that prompts the user to sign in again.
        // This case is typically triggered when the user is authenticated but their session has expired.
        toast.error("Your session has expired. Please sign in again.", {
          id: "session-expired",
          duration: 5000,
          // We reload the page to ensure that the navigation to the sign-in page
          // is handled inside the beforeLoad hook of the layout route.
          action: { label: "Sign in", onClick: () => window.location.reload() },
        });
      }
    },
  }),
});
