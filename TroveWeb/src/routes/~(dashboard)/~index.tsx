//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { createFileRoute, redirect } from "@tanstack/react-router";
import { ApiError, apiSessionSignal } from "@/lib/api/client";
import { listPlatformInferenceRoutes } from "@/lib/api/generated/sdk.gen";
import { zPlatformInferenceRoutes } from "@/lib/api/generated/zod.gen";
import { groupListQueryOptions } from "@/lib/queries/group";
import { studyListQueryOptions } from "@/lib/queries/study";
import { retryQuery } from "@/lib/queryClient";
import {
  credentialRequest,
  platformMetadata,
  readCredentialMetadata,
} from "./~platform/~inference/components/platformCredentialApi";

const retryDashboardList = (count: number, error: unknown) =>
  !(error instanceof ApiError && error.status === 403) &&
  retryQuery(count, error);

// This loader may be sharing a fetch with mounted query observers.
const waitForDashboardRead = <T,>(
  signal: AbortSignal,
  read: () => Promise<T>,
) => {
  signal.throwIfAborted();
  return new Promise<T>((resolve, reject) => {
    const cancel = () =>
      reject(new DOMException("Dashboard navigation cancelled.", "AbortError"));
    signal.addEventListener("abort", cancel, { once: true });
    void Promise.resolve()
      .then(() => {
        signal.throwIfAborted();
        return read();
      })
      .finally(() => signal.removeEventListener("abort", cancel))
      .then(resolve, reject);
  });
};

// Platform access is decided by the server. A 403 means the account has none.
const hasPlatformAccess = async (signal: AbortSignal) => {
  try {
    const { data } = await readCredentialMetadata(
      listPlatformInferenceRoutes(credentialRequest(signal)),
    );
    platformMetadata(zPlatformInferenceRoutes, data);
  } catch (error) {
    signal.throwIfAborted();
    if (error instanceof ApiError && error.status === 403) return false;
    throw error;
  }
  signal.throwIfAborted();
  return true;
};

export const Route = createFileRoute("/(dashboard)/")({
  beforeLoad: async ({ context: { queryClient }, abortController }) => {
    const signal = AbortSignal.any([
      abortController.signal,
      apiSessionSignal(),
    ]);
    const groups = await waitForDashboardRead(signal, () =>
      queryClient.query({
        ...groupListQueryOptions(),
        staleTime: "static",
        retry: retryDashboardList,
      }),
    ).catch(async (error: unknown) => {
      signal.throwIfAborted();
      if (!(error instanceof ApiError) || error.status !== 403) throw error;
      if (await hasPlatformAccess(signal))
        throw redirect({ to: "/platform/inference" });
      throw error;
    });
    signal.throwIfAborted();

    const firstGroup = groups.at(0);

    if (!firstGroup) {
      // A platform administrator who belongs to no team manages inference.
      if (await hasPlatformAccess(signal))
        throw redirect({ to: "/platform/inference" });
      throw redirect({ to: "/onboarding" });
    }

    const studies = await waitForDashboardRead(signal, () =>
      queryClient.query({
        ...studyListQueryOptions({ groupId: firstGroup.id }),
        retry: retryDashboardList,
      }),
    );
    signal.throwIfAborted();
    const firstStudy = studies.at(0);

    if (!firstStudy) {
      throw redirect({
        to: "/$group",
        params: { group: firstGroup.id },
      });
    }

    throw redirect({
      to: "/$group/$study",
      params: {
        group: firstGroup.id,
        study: firstStudy.id,
      },
    });
  },
});
