// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { createFileRoute, Link } from "@tanstack/react-router";
import { MinimalUserDropdown } from "@/components/interfaces/Header/MinimalUserDropdown";
import { useAuth } from "@/lib/auth/AuthProvider";
import { TeamInferenceSettings } from "./components/TeamInferenceSettings";

const TeamInferencePage = () => {
  const { group } = Route.useParams();
  const { user } = useAuth();
  return (
    <div className="min-w-0">
      <header className="bg-bg-secondary border-border-secondary [&_button]:text-text! [&_button:hover]:bg-bg-secondary-hover! [&_.bg-background]:text-text! flex min-h-(--header-height) items-center justify-between gap-2 border-b px-4">
        <Link
          to="/$group"
          params={{ group }}
          preload={false}
          className="text-text hover:bg-layer rounded-md px-3 py-2 text-sm font-medium focus-visible:outline-2 focus-visible:outline-offset-2"
        >
          Back to team
        </Link>
        <MinimalUserDropdown />
      </header>
      <main className="mx-auto grid w-full max-w-xl gap-5 px-4 py-8 sm:px-6">
        <h1 className="text-text text-xl font-medium">
          Team inference settings
        </h1>
        {user && (
          <TeamInferenceSettings
            key={group}
            groupId={group}
            memberships={user.groupMemberships}
          />
        )}
      </main>
    </div>
  );
};

export const Route = createFileRoute("/(dashboard)/$group/settings/inference")({
  component: TeamInferencePage,
  head: () => ({ meta: [{ title: "Team inference settings | Trove" }] }),
});
