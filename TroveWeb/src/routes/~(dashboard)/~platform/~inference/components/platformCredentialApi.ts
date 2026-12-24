// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { useQuery } from "@tanstack/react-query";
import type { ZodType } from "zod";
import { ApiError, client } from "@/lib/api/client";
import { listPlatformInferenceRoutesQueryKey } from "@/lib/api/generated/@tanstack/react-query.gen";
import { listPlatformInferenceRoutes } from "@/lib/api/generated/sdk.gen";
import type {
  InferenceCredentialRoute,
  PlatformInferenceRoutes,
} from "@/lib/api/generated/types.gen";
import { zPlatformInferenceRoutes } from "@/lib/api/generated/zod.gen";

client.interceptors.response.use((response, request, options) => {
  const { meta } = options as { meta?: Record<string, unknown> };
  if (response.ok || meta?.platformInferenceStatusOnly !== true) {
    return response;
  }
  request.signal.throwIfAborted();
  void response.body?.cancel().catch(() => undefined);
  // The generated client reads error bodies even for parseAs: "stream".
  return new Response(null, { status: response.status });
});

export const platformInferenceRequest = {
  meta: { platformInferenceStatusOnly: true },
  cache: "no-store",
  throwOnError: true,
} as const;

export const credentialRequest = (signal: AbortSignal) =>
  ({ ...platformInferenceRequest, signal }) as const;

// Strip fields outside the generated metadata contract before they enter the query cache.
export const platformMetadata = <T>(schema: ZodType<T>, data: unknown): T => {
  const result = schema.safeParse(data);
  if (!result.success) throw new Error("Invalid platform inference metadata");
  return result.data;
};

export interface PlatformAccess {
  session: AbortSignal;
  onAccessDenied: () => void;
}

export const credentialWriteRequest = (signal: AbortSignal) =>
  ({
    ...credentialRequest(signal),
    parseAs: "stream",
  }) as const;

export const requireCredentialWrite = async (
  request: Promise<{ response: Response }>,
) => {
  const { response } = await request;
  if (response.status !== 204) {
    await response.body?.cancel();
    throw new Error("Unexpected credential write response");
  }
};

export const credentialAccessDenied = (error: unknown) =>
  error instanceof ApiError && [401, 403].includes(error.status);

export const readCredentialMetadata = <T>(
  request: Promise<T>,
  denyAccess?: () => void,
) =>
  request.catch((error: unknown) => {
    if (credentialAccessDenied(error)) denyAccess?.();
    if (error instanceof ApiError) throw error;
    throw new Error("Unable to read platform inference metadata");
  });

export const credentialInventoryKey = ["platformInferenceCredentials"] as const;
export const credentialAssignmentsKey = [
  "platformInferenceCredentialAssignments",
] as const;
export const platformRoutesKey = listPlatformInferenceRoutesQueryKey();

export const usePlatformRoutes = ({
  session,
  onAccessDenied,
}: PlatformAccess) =>
  useQuery({
    queryKey: platformRoutesKey,
    queryFn: async ({ signal }) => {
      const { data } = await readCredentialMetadata(
        listPlatformInferenceRoutes(
          credentialRequest(AbortSignal.any([session, signal])),
        ),
        onAccessDenied,
      );
      return platformMetadata(zPlatformInferenceRoutes, data);
    },
    // A new review is required after reloading the reviewed routes.
    structuralSharing: false,
    gcTime: 0,
    networkMode: "always",
    retry: false,
  });

const pageSize = 25;

export const credentialPagination = {
  initialPageParam: undefined as string | undefined,
  getNextPageParam: (page: Array<{ id: string }>) =>
    page.length === pageSize ? page.at(-1)?.id : undefined,
  gcTime: 0,
  networkMode: "always",
  retry: false,
} as const;

export const credentialPage = (afterId: string | undefined) => ({
  afterId,
  limit: pageSize,
});

export type InventoryRoute = PlatformInferenceRoutes["routes"][number];

export const reviewedRoute = ({
  routeId,
  routeGeneration,
  evidenceSHA256,
}: InferenceCredentialRoute): InferenceCredentialRoute => ({
  routeId,
  routeGeneration,
  evidenceSHA256,
});

export const sameReviewedRoute = (
  route: InferenceCredentialRoute,
  reviewed: InferenceCredentialRoute,
) =>
  route.routeId === reviewed.routeId &&
  route.routeGeneration === reviewed.routeGeneration &&
  route.evidenceSHA256 === reviewed.evidenceSHA256;

export const matchesReviewedRoute = (
  route: InventoryRoute,
  reviewed: InferenceCredentialRoute,
) => route.active && sameReviewedRoute(route, reviewed);

export type RunCredentialWrite = (
  action: (signal: AbortSignal) => Promise<{ response: Response }>,
  options: {
    reviewed?: InferenceCredentialRoute;
    success?: string;
    onSuccess?: () => void;
    onFailure?: (error: unknown) => boolean;
    afterRefresh?: () => void;
    complete?: () => void;
    conflictMessage?: string;
    versionAttempt?: { credentialId: string; versionId: string };
  },
) => void;
