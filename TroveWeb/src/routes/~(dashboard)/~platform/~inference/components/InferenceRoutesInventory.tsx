//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import {
  Button,
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@schmiedmayerlab/grove-design-system";
import {
  type MutationFilters,
  useIsMutating,
  useMutation,
  useQueryClient,
} from "@tanstack/react-query";
import { useRef, useState } from "react";
import { Card } from "@/components/ui/Card";
import { ApiError } from "@/lib/api/client";
import { setPlatformInferenceDefaultRoute } from "@/lib/api/generated/sdk.gen";
import type {
  PlatformInferenceRoutes,
  PlatformInferenceRouteSelection,
  SetPlatformInferenceDefaultRouteData,
} from "@/lib/api/generated/types.gen";
import {
  type PlatformAccess,
  platformInferenceRequest,
  platformRoutesKey,
  usePlatformRoutes,
} from "./platformCredentialApi";
import { PlatformDefaultTeamEligibility } from "./PlatformDefaultTeamEligibility";

type InventoryRoute = PlatformInferenceRoutes["routes"][number];

interface RouteConfirmation {
  route: InventoryRoute;
  expectedRevision: string;
  session: AbortSignal;
}

const inventoryFilter = {
  queryKey: platformRoutesKey,
  exact: true,
};
const defaultRouteMutationKey = ["setPlatformInferenceDefaultRoute"] as const;

const pendingDefaultRouteWrite = (session: AbortSignal): MutationFilters => ({
  mutationKey: defaultRouteMutationKey,
  exact: true,
  predicate: ({ state }) => {
    const { variables } = state;
    return (
      typeof variables === "object" &&
      variables !== null &&
      "signal" in variables &&
      variables.signal === session
    );
  },
});

const isAccessDenied = (error: unknown) =>
  error instanceof ApiError && (error.status === 401 || error.status === 403);

const matchesRoute = (
  route: InventoryRoute,
  selection: PlatformInferenceRouteSelection | undefined,
) =>
  route.routeId === selection?.routeId &&
  route.routeGeneration === selection.routeGeneration;

const canConfirm = (
  data: PlatformInferenceRoutes | undefined,
  confirmation: RouteConfirmation,
) =>
  !confirmation.session.aborted &&
  data?.defaultSettings.revision === confirmation.expectedRevision &&
  data.routes.some(
    (route) =>
      route.active &&
      matchesRoute(route, confirmation.route) &&
      route.model === confirmation.route.model &&
      route.evidenceSHA256 === confirmation.route.evidenceSHA256,
  );

const routeDetailsClassName =
  "[&_dt]:text-text-secondary grid gap-4 text-sm sm:grid-cols-2 lg:grid-cols-3 [&_bdi]:font-mono [&_bdi]:break-all";

const DefaultRouteDetails = ({
  selection,
  route,
}: {
  selection: PlatformInferenceRouteSelection;
  route?: InventoryRoute;
}) => (
  <dl className={routeDetailsClassName}>
    <div>
      <dt>Route ID</dt>
      <dd>
        <bdi>{selection.routeId}</bdi>
      </dd>
    </div>
    <div>
      <dt>Generation</dt>
      <dd>
        <bdi dir="ltr">{selection.routeGeneration}</bdi>
      </dd>
    </div>
    {route && (
      <div>
        <dt>Model</dt>
        <dd>
          <bdi>{route.model}</bdi>
        </dd>
      </div>
    )}
  </dl>
);

const CurrentDefault = ({
  selection,
  route,
}: {
  selection?: PlatformInferenceRouteSelection;
  route?: InventoryRoute;
}) => {
  if (!selection) {
    return <p className="text-sm">No platform default is selected.</p>;
  }

  const registration = route?.active ? "Active" : "Inactive";
  return (
    <>
      <DefaultRouteDetails selection={selection} route={route} />
      <p className="text-sm">{route ? registration : "Unavailable"}</p>
    </>
  );
};

export const InferenceRoutesInventory = ({
  session,
  onAccessDenied,
  onRosterConflict,
}: PlatformAccess & { onRosterConflict: () => void }) => {
  const queryClient = useQueryClient();
  const [confirmation, setConfirmation] = useState<RouteConfirmation>();
  const [conflictSession, setConflictSession] = useState<AbortSignal>();
  const inventory = usePlatformRoutes({ session, onAccessDenied });
  const saving = useIsMutating(pendingDefaultRouteWrite(session)) > 0;
  const save = useMutation({
    mutationFn: async ({
      body,
      signal,
    }: {
      body: SetPlatformInferenceDefaultRouteData["body"];
      signal: AbortSignal;
    }) => {
      const { response } = await setPlatformInferenceDefaultRoute({
        ...platformInferenceRequest,
        body,
        signal,
        parseAs: "stream",
      });
      void response.body?.cancel().catch(() => undefined);
    },
    mutationKey: defaultRouteMutationKey,
    gcTime: 0,
    networkMode: "always",
    retry: false,
    onSettled: async (_data, error, { signal }) => {
      const stillActive = () => !signal.aborted;
      if (!stillActive()) return;
      if (isAccessDenied(error)) {
        onAccessDenied();
        return;
      }
      // Discard reads started during the write, including on a return visit.
      await queryClient.cancelQueries(inventoryFilter);
      if (stillActive()) await queryClient.invalidateQueries(inventoryFilter);
    },
  });
  const openerRef = useRef<HTMLButtonElement>(null);
  const defaultHeadingRef = useRef<HTMLHeadingElement>(null);

  if (
    inventory.isPending ||
    (inventory.isFetching &&
      (inventory.isError || !inventory.isFetchedAfterMount))
  ) {
    return <p role="status">Loading inference routes…</p>;
  }

  if (inventory.isError) {
    if (inventory.error instanceof ApiError && inventory.error.status === 403) {
      return (
        <p role="alert">
          Only platform administrators can view inference routes.
        </p>
      );
    }

    return (
      <div className="flex flex-wrap items-center gap-3">
        <p role="alert">Unable to load inference routes.</p>
        <Button
          variant="outline"
          className="text-text"
          size="sm"
          onClick={() => void inventory.refetch()}
        >
          Retry
        </Button>
      </div>
    );
  }

  const { routes, defaultSettings } = inventory.data;
  const { selection } = defaultSettings;
  const selectedRoute = routes.find((route) => matchesRoute(route, selection));
  const isCurrentDefault = () => {
    const latest = queryClient.getQueryState<PlatformInferenceRoutes>(
      inventoryFilter.queryKey,
    );
    return (
      !session.aborted &&
      !queryClient.isMutating(pendingDefaultRouteWrite(session)) &&
      latest?.status === "success" &&
      latest.fetchStatus === "idle" &&
      !latest.isInvalidated &&
      latest.data?.defaultSettings.revision === defaultSettings.revision &&
      latest.data.routes.some(
        (route) =>
          route.active &&
          matchesRoute(route, selection) &&
          matchesRoute(route, latest.data?.defaultSettings.selection),
      )
    );
  };
  const confirmationIsCurrent =
    confirmation && canConfirm(inventory.data, confirmation);

  const confirmDefaultRoute = () => {
    if (
      !confirmation ||
      queryClient.isMutating(pendingDefaultRouteWrite(confirmation.session))
    )
      return;
    const latest = queryClient.getQueryState<PlatformInferenceRoutes>(
      inventoryFilter.queryKey,
    );
    if (
      latest?.status !== "success" ||
      latest.fetchStatus !== "idle" ||
      latest.isInvalidated ||
      session.aborted ||
      !canConfirm(latest.data, confirmation)
    )
      return;

    const { route, expectedRevision } = confirmation;
    save.mutate(
      {
        body: {
          expectedRevision,
          selection: {
            routeId: route.routeId,
            routeGeneration: route.routeGeneration,
          },
          evidenceSHA256: route.evidenceSHA256,
        },
        signal: session,
      },
      {
        onSettled: () => {
          if (!session.aborted) setConfirmation(undefined);
        },
      },
    );
  };

  let saveError: string | undefined;
  if (
    save.isError &&
    save.variables.signal === session &&
    !isAccessDenied(save.error)
  ) {
    saveError =
      save.error instanceof ApiError && save.error.status === 409 ?
        "The route or platform default changed. Review the refreshed inventory before choosing a default."
      : "Unable to confirm the default route change.";
  }

  return (
    <>
      <Card>
        <section
          aria-labelledby="platform-default-route"
          className="grid gap-3 p-(--card-padding)"
        >
          <h2
            id="platform-default-route"
            ref={defaultHeadingRef}
            tabIndex={-1}
            className="font-medium"
          >
            Platform default route
          </h2>
          {saving && inventory.isFetching ?
            <p role="status">Refreshing the platform default…</p>
          : <CurrentDefault selection={selection} route={selectedRoute} />}
          {conflictSession === session && (
            <p role="alert">
              The platform default or team eligibility changed. Review the
              current settings.
            </p>
          )}
          {selectedRoute?.active && !saving && !session.aborted && (
            <PlatformDefaultTeamEligibility
              key={defaultSettings.revision}
              defaultRevision={defaultSettings.revision}
              session={session}
              disabled={inventory.isFetching}
              isCurrentDefault={isCurrentDefault}
              refreshDefault={async () => {
                setConflictSession(session);
                onRosterConflict();
                await queryClient.cancelQueries(inventoryFilter);
                if (!session.aborted)
                  await queryClient.invalidateQueries(inventoryFilter);
              }}
              onAccessDenied={onAccessDenied}
              onWrite={() => setConflictSession(undefined)}
            />
          )}
        </section>
      </Card>
      {saveError && <p role="alert">{saveError}</p>}
      {routes.length === 0 ?
        <p role="status">No inference routes are configured.</p>
      : <Card>
          <ul role="list" aria-label="Inference routes" className="divide-y">
            {routes.map((route) => (
              <li key={route.routeId} className="p-(--card-padding)">
                <dl className={routeDetailsClassName}>
                  <div>
                    <dt>Route ID</dt>
                    <dd>
                      <bdi>{route.routeId}</bdi>
                    </dd>
                  </div>
                  <div>
                    <dt>Model</dt>
                    <dd>
                      <bdi>{route.model}</bdi>
                    </dd>
                  </div>
                  <div>
                    <dt>Registration status</dt>
                    <dd>{route.active ? "Active" : "Inactive"}</dd>
                  </div>
                  <div>
                    <dt>Generation</dt>
                    <dd>
                      <bdi dir="ltr">{route.routeGeneration}</bdi>
                    </dd>
                  </div>
                  <div>
                    <dt>Revision</dt>
                    <dd>
                      <bdi>{route.routeRevision}</bdi>
                    </dd>
                  </div>
                  <div>
                    <dt>Evidence SHA-256</dt>
                    <dd>
                      <bdi dir="ltr">{route.evidenceSHA256}</bdi>
                    </dd>
                  </div>
                </dl>
                {route.active && !matchesRoute(route, selection) && (
                  <Button
                    variant="outline"
                    size="sm"
                    className="text-text mt-4"
                    aria-label={`Set as default (${route.routeId})`}
                    disabled={saving || inventory.isFetching}
                    onClick={(event) => {
                      openerRef.current = event.currentTarget;
                      save.reset();
                      setConflictSession(undefined);
                      setConfirmation({
                        route,
                        expectedRevision: defaultSettings.revision,
                        session,
                      });
                    }}
                  >
                    Set as default
                  </Button>
                )}
              </li>
            ))}
          </ul>
        </Card>
      }
      <Dialog
        open={confirmation !== undefined}
        onOpenChange={(open) => {
          if (
            !open &&
            !queryClient.isMutating(pendingDefaultRouteWrite(session))
          )
            setConfirmation(undefined);
        }}
      >
        <DialogContent
          onCloseAutoFocus={(event) => {
            event.preventDefault();
            if (openerRef.current?.isConnected && !openerRef.current.disabled) {
              openerRef.current.focus();
            } else {
              defaultHeadingRef.current?.focus();
            }
          }}
        >
          <DialogHeader>
            <DialogTitle>Set platform default route</DialogTitle>
            <DialogDescription>
              Confirm the route, generation, and model for the platform default.
            </DialogDescription>
          </DialogHeader>
          {confirmation && (
            <DefaultRouteDetails
              selection={confirmation.route}
              route={confirmation.route}
            />
          )}
          {!saving && confirmation && !confirmationIsCurrent && (
            <p role="alert">
              The inventory changed. Close this dialog and review the route
              again.
            </p>
          )}
          <DialogFooter>
            <Button
              variant="outline"
              className="text-text"
              disabled={saving}
              onClick={() => setConfirmation(undefined)}
            >
              Cancel
            </Button>
            <Button
              disabled={
                saving || inventory.isFetching || !confirmationIsCurrent
              }
              onClick={confirmDefaultRoute}
            >
              {saving ? "Saving…" : "Confirm default route"}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </>
  );
};
