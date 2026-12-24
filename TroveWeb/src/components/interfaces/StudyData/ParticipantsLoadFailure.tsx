// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { Button } from "@schmiedmayerlab/grove-design-system";
import { Card } from "@/components/ui/Card";
import { ApiError } from "@/lib/api/client";

const failureMessage = (subject: string, error: unknown) => {
  if (error instanceof ApiError) {
    switch (error.status) {
      case 401:
        return "Your session is no longer authorized. Sign in again.";
      case 403:
        return "You do not have permission to see this study's participants. Contact your group administrator.";
      case 429:
        return "Too many requests. Wait a minute, then try again.";
      case 503:
        return `${subject} is temporarily unavailable. Try again in a moment.`;
    }
  }
  return `${subject} could not be loaded.`;
};

/** Each request is an audited disclosure, so a refused request offers no retry. */
export const ParticipantsLoadFailure = ({
  subject,
  error,
  onRetry,
}: {
  subject: string;
  error: unknown;
  onRetry: () => void;
}) => {
  const refused =
    error instanceof ApiError && (error.status === 401 || error.status === 403);
  return (
    <Card className="flex flex-wrap items-center gap-3 p-4">
      <p role="alert">{failureMessage(subject, error)}</p>
      {!refused && (
        <Button type="button" size="xs" variant="outlineBg" onClick={onRetry}>
          Retry
        </Button>
      )}
    </Card>
  );
};
