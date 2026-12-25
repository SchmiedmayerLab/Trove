// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { ApiError } from "../api/client";
import { getStudyOmissions } from "../api/generated/sdk.gen";
import type {
  CollectionOmissionKind,
  StudyOmissionPage,
} from "../api/generated/types.gen";
import { zStudyOmissionPage } from "../api/generated/zod.gen";

/** One explicit, audited disclosure. Like study data, it is never placed in the shared query cache. */
export const loadStudyOmissions = async (
  studyId: string,
  limit: number,
  before: string | undefined,
  signal: AbortSignal,
): Promise<StudyOmissionPage> => {
  const { data } = await getStudyOmissions({
    path: { studyId },
    query: { limit, before },
    signal,
    cache: "no-store",
    throwOnError: true,
  });
  signal.throwIfAborted();
  const page = zStudyOmissionPage.parse(data);
  if (
    page.studyId.toLowerCase() !== studyId.toLowerCase() ||
    page.omissions.length > limit ||
    page.total < page.omissions.length
  ) {
    throw new Error("Invalid study omission response");
  }
  return page;
};

export const omissionKindLabel = (kind: CollectionOmissionKind): string =>
  kind === "record-refused" ? "Record skipped" : "Fields not carried";

/** The last path segment of a profile URL, which names the stream; the full URL stays available as a title. */
export const streamLabel = (profile: string, sourceType: string): string => {
  const name = profile.split("/").filter(Boolean).pop() ?? profile;
  return `${name} (${sourceType})`;
};

export const studyOmissionsErrorMessage = (error: unknown): string => {
  if (error instanceof ApiError) {
    switch (error.status) {
      case 401:
        return "Your session is no longer authorized. Sign in again.";
      case 403:
        return "You do not have permission to read this study's data. Contact your group administrator.";
      case 400:
        return "The page is no longer available. Load the first page again.";
      case 503:
        return "Omitted records are temporarily unavailable. Try again.";
    }
  }
  return "Unable to load omitted records. Try again.";
};
