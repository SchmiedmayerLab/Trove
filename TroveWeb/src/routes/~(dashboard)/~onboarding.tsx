//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { Button } from "@schmiedmayerlab/grove-design-system";
import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, redirect, useRouter } from "@tanstack/react-router";
import { Users } from "lucide-react";
import { useState } from "react";
import { OnboardingLayout } from "@/components/layouts/OnboardingLayout";
import { FeaturedIconContainer } from "@/components/ui/FeaturedIconContainer";
import type { TeamInvitationAcceptance } from "@/lib/api/generated/types.gen";
import { useAuth } from "@/lib/auth/AuthProvider";
import { groupListQueryOptions } from "@/lib/queries/group";
import {
  acceptPendingTeamInvitations,
  useTeamInvitationAcceptance,
} from "@/lib/teamInvitationAcceptance";

/**
 * What a signed-in researcher without a team does next: ask a team administrator for an invitation. Without an
 * acceptance result, because the check failed or has not run, it names no identity.
 */
export const OnboardingInstructions = ({
  acceptance,
}: {
  acceptance?: Pick<TeamInvitationAcceptance, "identity" | "identityKind">;
}) => {
  if (!acceptance)
    return <p>Ask an administrator of your team to invite you.</p>;
  if (!acceptance.identity)
    return (
      <p>
        Ask an administrator of your team to invite you. Your sign-in does not
        include an account name or verified email address that an invitation can
        name, so ask the operator of this deployment for help.
      </p>
    );
  return (
    <p>
      Ask an administrator of your team to invite you with the{" "}
      {acceptance.identityKind === "account" ? "account name" : "email address"}{" "}
      <strong className="font-medium" dir="auto">
        {acceptance.identity}
      </strong>
      . You join the team when you sign in again or check for invitations here.
    </p>
  );
};

const OnboardingRoute = () => {
  const { logout } = useAuth();
  const queryClient = useQueryClient();
  const router = useRouter();
  const acceptance = useTeamInvitationAcceptance();
  const [checking, setChecking] = useState(false);
  const [status, setStatus] = useState("");

  const checkAgain = async () => {
    setChecking(true);
    setStatus("");
    try {
      const result = await acceptPendingTeamInvitations(queryClient, {
        force: true,
      });
      if (result?.accepted.length) {
        // The start route opens the first team of the refreshed list.
        await router.navigate({ to: "/" });
        return;
      }
      setStatus(
        result ?
          "There is no pending invitation for you."
        : "Invitations could not be checked. Try again later.",
      );
    } catch {
      // The session ended during the check; the sign-in page takes over.
    } finally {
      setChecking(false);
    }
  };

  return (
    <OnboardingLayout>
      <div className="flex-center max-w-lg flex-col gap-6 text-center">
        <FeaturedIconContainer>
          <div className="bg-bg flex-center size-full inset-shadow-sm">
            <Users aria-hidden="true" className="opacity-80" />
          </div>
        </FeaturedIconContainer>
        <div className="flex-center flex-col gap-2">
          <h1 className="text-text text-lg/tight font-medium text-balance">
            You are not a member of a team
          </h1>
          <OnboardingInstructions acceptance={acceptance.data} />
          {/* Only the check at sign-in; a failed check on request reports in the status line. */}
          {acceptance.isError && !acceptance.data && !checking && !status && (
            <p>Invitations could not be checked at sign-in.</p>
          )}
        </div>
        <div className="flex flex-wrap justify-center gap-3">
          <Button onClick={() => void checkAgain()} isPending={checking}>
            Check for invitations
          </Button>
          <Button variant="outline" onClick={logout}>
            Sign out
          </Button>
        </div>
        <p role="status" className="min-h-6">
          {status}
        </p>
      </div>
    </OnboardingLayout>
  );
};

export const Route = createFileRoute("/(dashboard)/onboarding")({
  beforeLoad: async ({ context: { queryClient } }) => {
    const groups = await queryClient.query({
      ...groupListQueryOptions(),
      staleTime: "static",
    });
    const firstGroup = groups.at(0);
    if (firstGroup) {
      throw redirect({
        to: "/$group",
        params: { group: firstGroup.id },
      });
    }
  },
  component: OnboardingRoute,
});
