//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute, Link, useRouter } from "@tanstack/react-router";
import { Fragment, useLayoutEffect, useState } from "react";
import { MinimalUserDropdown } from "@/components/interfaces/Header/MinimalUserDropdown";
import { apiSessionSignal } from "@/lib/api/client";
import { InferenceRoutesInventory } from "./~inference/components/InferenceRoutesInventory";
import {
  credentialAssignmentsKey,
  credentialInventoryKey,
  platformRoutesKey,
} from "./~inference/components/platformCredentialApi";
import { PlatformCredentialSettings } from "./~inference/components/PlatformCredentialSettings";
import { defaultTeamsQueryKey } from "./~inference/components/PlatformDefaultTeamEligibility";

const InferenceRoutesPage = () => {
  const router = useRouter();
  const queryClient = useQueryClient();
  const [visit, setVisit] = useState<{
    key: number;
    controller: AbortController;
    session: AbortSignal;
  }>();
  useLayoutEffect(() => {
    const apiSession = apiSessionSignal();
    let key = 0;
    const startVisit = () => {
      const controller = new AbortController();
      const next = {
        key: ++key,
        controller,
        session: AbortSignal.any([apiSession, controller.signal]),
      };
      setVisit(next);
      return next;
    };
    // Mount the write controls only after layout cleanup can cancel their visit.
    // eslint-disable-next-line @eslint-react/set-state-in-effect
    let current = startVisit();
    let leaving = false;
    let pageHidden = false;
    const endVisit = () => {
      current.controller.abort();
      setVisit(undefined);
    };
    const onPageHide = () => {
      pageHidden = true;
      endVisit();
    };
    const onPageShow = (event: PageTransitionEvent) => {
      if (!event.persisted || !pageHidden) return;
      pageHidden = false;
      if (!leaving && !apiSession.aborted) current = startVisit();
    };
    window.addEventListener("pagehide", onPageHide);
    window.addEventListener("pageshow", onPageShow);
    const unsubscribe = router.subscribe(
      "onBeforeNavigate",
      ({ toLocation }) => {
        const [, , target] = router.getMatchedRoutes(toLocation.pathname);
        if (target?.id !== Route.id) {
          leaving = true;
          endVisit();
          return;
        }
        // A second navigation can return here before the first one unmounts us.
        if (leaving && !pageHidden && !apiSession.aborted)
          current = startVisit();
        leaving = false;
      },
    );
    return () => {
      unsubscribe();
      window.removeEventListener("pagehide", onPageHide);
      window.removeEventListener("pageshow", onPageShow);
      current.controller.abort();
    };
  }, [router]);
  const [denied, setDenied] = useState(false);
  const [rosterConflict, setRosterConflict] = useState(0);
  const onRosterConflict = () => {
    if (visit && !visit.session.aborted)
      setRosterConflict((count) => count + 1);
  };
  const onAccessDenied = () => {
    if (!visit || visit.session.aborted) return;
    visit.controller.abort();
    setDenied(true);
    for (const queryKey of [
      platformRoutesKey,
      defaultTeamsQueryKey,
      credentialInventoryKey,
      credentialAssignmentsKey,
    ]) {
      queryClient.removeQueries({ queryKey });
    }
  };

  return (
    <div className="min-w-0">
      <header className="bg-bg-secondary border-border-secondary [&_button]:text-text sticky top-0 z-10 flex min-h-(--header-height) items-center justify-between gap-2 border-b px-4">
        <Link
          to="/"
          preload={false}
          className="text-text hover:bg-layer rounded-md px-3 py-2 text-sm font-medium focus-visible:outline-2 focus-visible:outline-offset-2"
        >
          Trove
        </Link>
        <MinimalUserDropdown />
      </header>
      <main className="mx-auto grid w-full max-w-5xl gap-4 px-4 py-8 sm:px-6">
        <h1 className="text-text text-xl font-medium">
          Platform inference routes
        </h1>
        {denied ?
          <p role="alert">
            Only platform administrators can view inference routes.
          </p>
        : visit && (
            <Fragment key={visit.key}>
              <InferenceRoutesInventory
                onRosterConflict={onRosterConflict}
                session={visit.session}
                onAccessDenied={onAccessDenied}
              />
              <PlatformCredentialSettings
                rosterConflict={rosterConflict}
                onRosterConflict={onRosterConflict}
                session={visit.session}
                onAccessDenied={onAccessDenied}
              />
            </Fragment>
          )
        }
      </main>
    </div>
  );
};

export const Route = createFileRoute("/(dashboard)/platform/inference")({
  component: InferenceRoutesPage,
  head: () => ({ meta: [{ title: "Platform inference routes | Trove" }] }),
});
