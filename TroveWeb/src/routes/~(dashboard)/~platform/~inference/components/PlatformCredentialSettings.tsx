// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { Button } from "@schmiedmayerlab/grove-design-system";
import {
  type InfiniteData,
  useInfiniteQuery,
  useQueryClient,
} from "@tanstack/react-query";
import { useRef, useState } from "react";
import { Card } from "@/components/ui/Card";
import { ApiError } from "@/lib/api/client";
import {
  listPlatformInferenceCredentials,
  registerPlatformInferenceCredential,
} from "@/lib/api/generated/sdk.gen";
import type {
  InferenceCredentialRoute,
  PlatformInferenceCredentialMetadata,
} from "@/lib/api/generated/types.gen";
import { zListPlatformInferenceCredentialsResponse } from "@/lib/api/generated/zod.gen";
import {
  credentialAccessDenied,
  credentialAssignmentsKey,
  credentialInventoryKey,
  credentialPage,
  credentialPagination,
  credentialRequest,
  credentialWriteRequest,
  platformRoutesKey,
  usePlatformRoutes,
  matchesReviewedRoute,
  readCredentialMetadata,
  type PlatformAccess,
  platformMetadata,
  requireCredentialWrite,
  type InventoryRoute,
  type RunCredentialWrite,
  sameReviewedRoute,
} from "./platformCredentialApi";
import { PlatformCredentialAssignments } from "./PlatformCredentialAssignments";
import {
  type CredentialAction,
  PlatformCredentialDialog,
  type RegistrationAttempt,
} from "./PlatformCredentialDialog";
import { defaultTeamsQueryKey } from "./PlatformDefaultTeamEligibility";

const noRoutes: InventoryRoute[] = [];
const credentialQueryKeys = [
  credentialInventoryKey,
  credentialAssignmentsKey,
  platformRoutesKey,
];

const versionAttemptStatus = (
  credential: PlatformInferenceCredentialMetadata,
  versionId: string,
) => {
  if (credential.revoked) return "The credential is revoked.";
  if (credential.activeVersionId?.toLowerCase() === versionId) {
    return "This version is active.";
  }
  if (credential.pendingVersionId?.toLowerCase() === versionId) {
    return "This version is pending.";
  }
  return "The inventory does not show this version as active or pending.";
};

export const PlatformCredentialSettings = ({
  session,
  onAccessDenied,
  rosterConflict,
  onRosterConflict,
}: PlatformAccess & {
  rosterConflict: number;
  onRosterConflict: () => void;
}) => {
  const queryClient = useQueryClient();
  const [openDialog, setOpenDialog] = useState<{
    action: CredentialAction;
    session: AbortSignal;
  }>();
  const dialog =
    openDialog?.session === session ? openDialog.action : undefined;
  const [registration, setRegistration] = useState<RegistrationAttempt>();
  const [registrationError, setRegistrationError] = useState<string>();
  const [assignmentId, setAssignmentId] = useState<string>();
  const [saving, setSaving] = useState(false);
  const writePendingRef = useRef(false);
  const openerRef = useRef<HTMLButtonElement>(null);
  const headingRef = useRef<HTMLHeadingElement>(null);
  const [notice, setNotice] = useState<{ text: string; error?: boolean }>();
  const [versionAttempts, setVersionAttempts] = useState<
    Record<string, string>
  >({});
  const inventory = useInfiniteQuery({
    ...credentialPagination,
    queryKey: credentialInventoryKey,
    queryFn: async ({ signal, pageParam }) => {
      const { data } = await readCredentialMetadata(
        listPlatformInferenceCredentials({
          ...credentialRequest(AbortSignal.any([session, signal])),
          query: credentialPage(pageParam),
        }),
        onAccessDenied,
      );
      return platformMetadata(zListPlatformInferenceCredentialsResponse, data);
    },
  });

  const routeInventory = usePlatformRoutes({ session, onAccessDenied });
  const rows =
    inventory.isSuccess && inventory.isFetchedAfterMount ?
      inventory.data.pages.flat()
    : [];
  const routes =
    routeInventory.isSuccess ? routeInventory.data.routes : noRoutes;
  const defaultSettings = routeInventory.data?.defaultSettings;
  const selection = defaultSettings?.selection;
  const defaultRevision =
    (
      selection &&
      routes.some(
        ({ active, routeId, routeGeneration }) =>
          active &&
          routeId === selection.routeId &&
          routeGeneration === selection.routeGeneration,
      )
    ) ?
      defaultSettings.revision
    : undefined;
  const isCurrentVisit = () => !session.aborted;
  const refreshDefault = async () => {
    if (!isCurrentVisit()) return;
    onRosterConflict();
    await queryClient.cancelQueries({ queryKey: platformRoutesKey });
    if (isCurrentVisit())
      await queryClient.invalidateQueries({ queryKey: platformRoutesKey });
  };
  const refreshAssignmentRoster = async () => {
    if (!isCurrentVisit()) return;
    onRosterConflict();
    if (!defaultRevision) return;
    const affected = { queryKey: [...defaultTeamsQueryKey, defaultRevision] };
    // Discard reads started before the conflict, including those for page one.
    await queryClient.cancelQueries(affected);
    if (isCurrentVisit()) await queryClient.invalidateQueries(affected);
  };
  const hasCurrentRoute = (reviewed: InferenceCredentialRoute) => {
    const latest = queryClient.getQueryState(platformRoutesKey);
    return (
      latest?.status === "success" &&
      latest.fetchStatus === "idle" &&
      !latest.isInvalidated &&
      latest.data === routeInventory.data &&
      routes.some((route) => matchesReviewedRoute(route, reviewed))
    );
  };
  const dialogRow =
    dialog && "credential" in dialog ? dialog.credential : undefined;
  const current =
    !dialogRow ||
    rows.some(
      (row) =>
        row.id === dialogRow.id &&
        sameReviewedRoute(row.route, dialogRow.route) &&
        row.activeVersionId === dialogRow.activeVersionId &&
        row.pendingVersionId === dialogRow.pendingVersionId &&
        row.revoked === dialogRow.revoked,
    );
  const refresh = async () => {
    if (!isCurrentVisit()) return;
    await Promise.all(
      credentialQueryKeys.map((queryKey) =>
        queryClient.cancelQueries({ queryKey }),
      ),
    );
    if (isCurrentVisit()) {
      await Promise.all(
        credentialQueryKeys.map((queryKey) =>
          queryClient.invalidateQueries({ queryKey }),
        ),
      );
    }
  };

  const run: RunCredentialWrite = (
    write,
    {
      reviewed,
      success,
      onSuccess,
      onFailure,
      complete,
      afterRefresh,
      conflictMessage,
      versionAttempt,
    },
  ) => {
    const latest = queryClient.getQueryState(credentialInventoryKey);
    if (
      session.aborted ||
      writePendingRef.current ||
      latest?.status !== "success" ||
      latest.fetchStatus !== "idle" ||
      latest.isInvalidated ||
      latest.data !== inventory.data ||
      (reviewed && !hasCurrentRoute(reviewed))
    )
      return;
    writePendingRef.current = true;
    setSaving(true);
    setNotice(undefined);
    if (versionAttempt) {
      const { credentialId, versionId } = versionAttempt;
      setVersionAttempts((attempts) => ({
        ...attempts,
        [credentialId]: versionId,
      }));
    }
    void (async () => {
      let accessLost = false;
      try {
        await requireCredentialWrite(write(session));
        if (!session.aborted) {
          if (success) setNotice({ text: success });
          onSuccess?.();
        }
      } catch (error) {
        if (session.aborted) return;
        if (credentialAccessDenied(error)) {
          accessLost = true;
          onAccessDenied();
        } else if (!versionAttempt && !onFailure?.(error)) {
          setNotice({
            text:
              (
                conflictMessage &&
                error instanceof ApiError &&
                error.status === 409
              ) ?
                conflictMessage
              : "Could not confirm the change. Review the inventory before trying again.",
            error: true,
          });
        }
      } finally {
        if (!session.aborted && !accessLost) {
          complete?.();
          await refresh();
          if (isCurrentVisit()) afterRefresh?.();
        }
        writePendingRef.current = false;
        if (!session.aborted) setSaving(false);
      }
    })();
  };

  const register = (attempt: RegistrationAttempt) => {
    const { credentialId, route, label } = attempt;
    const finish = () => {
      setRegistration(undefined);
      setRegistrationError(undefined);
      setNotice({ text: "Credential registered." });
      setOpenDialog(undefined);
    };
    let needsReconciliation = false;
    run(
      (signal) => {
        setRegistrationError(undefined);
        return registerPlatformInferenceCredential({
          ...credentialWriteRequest(signal),
          path: { credentialId },
          body: { route, label },
        });
      },
      {
        reviewed: route,
        onSuccess: finish,
        onFailure: (error) => {
          needsReconciliation =
            !!registration ||
            !(error instanceof ApiError) ||
            error.status >= 500 ||
            error.status === 408;
          if (needsReconciliation) setRegistration(attempt);
          setRegistrationError(
            needsReconciliation ?
              "Could not confirm registration. Retry to send the same request."
            : "Registration failed. Review the refreshed routes and try again.",
          );
          return true;
        },
        afterRefresh: () => {
          if (session.aborted || !needsReconciliation) return;
          const latest = queryClient.getQueryState<
            InfiniteData<PlatformInferenceCredentialMetadata[]>
          >(credentialInventoryKey);
          if (
            latest?.status === "success" &&
            !latest.isInvalidated &&
            latest.data?.pages.some((page) =>
              page.some(
                (row) =>
                  row.id.toLowerCase() === credentialId.toLowerCase() &&
                  row.label === label &&
                  sameReviewedRoute(row.route, route),
              ),
            )
          )
            finish();
        },
      },
    );
  };

  const busy = saving || inventory.isFetching;
  const open = (action: CredentialAction, button: HTMLButtonElement) => {
    openerRef.current = button;
    setNotice(undefined);
    setOpenDialog({ action, session });
  };

  return (
    <section aria-labelledby="platform-credentials-heading">
      <Card className="grid gap-4 p-(--card-padding)">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <h2
            id="platform-credentials-heading"
            tabIndex={-1}
            ref={headingRef}
            className="font-medium"
          >
            Platform credentials
          </h2>
          <div className="flex flex-wrap gap-2">
            <Button
              variant="outline"
              className="text-text"
              size="sm"
              disabled={busy || routeInventory.isFetching}
              onClick={() => {
                void refresh();
              }}
            >
              Refresh inventory
            </Button>
            <Button
              size="sm"
              disabled={busy || !inventory.isSuccess}
              onClick={(event) =>
                open({ kind: "register" }, event.currentTarget)
              }
            >
              Register credential
            </Button>
          </div>
        </div>
        {saving && <p role="status">Updating platform credentials…</p>}
        {notice && (
          <p role={notice.error ? "alert" : "status"}>{notice.text}</p>
        )}
        {inventory.isPending && (
          <p role="status">Loading platform credentials…</p>
        )}
        {inventory.isError && (
          <p role="alert">Could not load platform credentials.</p>
        )}
        {inventory.isSuccess && rows.length === 0 && (
          <p role="status">No platform credentials are registered.</p>
        )}
        {!!rows.length && (
          <ul className="divide-y" aria-label="Platform credential inventory">
            {rows.map((credential) => {
              const pending = credential.pendingVersionId;
              const active = credential.activeVersionId;
              const versionStatus = active ? "Active" : "No active version";
              const attemptedVersion = versionAttempts[credential.id];
              const routeAvailable = routes.some((route) =>
                matchesReviewedRoute(route, credential.route),
              );
              const assignmentsOpen = assignmentId === credential.id;
              return (
                <li key={credential.id} className="grid gap-3 py-4">
                  <h3 className="font-medium wrap-anywhere">
                    <bdi>{credential.label}</bdi>
                  </h3>
                  <dl className="[&_dt]:text-text-secondary grid gap-3 text-sm sm:grid-cols-2 [&_bdi]:font-mono [&_dd]:wrap-anywhere">
                    <div>
                      <dt>Credential ID</dt>
                      <dd>
                        <bdi>{credential.id}</bdi>
                      </dd>
                    </div>
                    <div>
                      <dt>Status</dt>
                      <dd>{credential.revoked ? "Revoked" : versionStatus}</dd>
                    </div>
                    <div>
                      <dt>Route</dt>
                      <dd>
                        <bdi>{credential.route.routeId}</bdi>
                      </dd>
                    </div>
                    <div>
                      <dt>Route generation</dt>
                      <dd>
                        <bdi>{credential.route.routeGeneration}</bdi>
                      </dd>
                    </div>
                    <div>
                      <dt>Active version</dt>
                      <dd>
                        {active ?
                          <bdi>{active}</bdi>
                        : "None"}
                      </dd>
                    </div>
                    {attemptedVersion && !busy && (
                      <p className="text-sm" role="status">
                        Version <bdi>{attemptedVersion}</bdi>.{" "}
                        {versionAttemptStatus(credential, attemptedVersion)}
                      </p>
                    )}
                    {pending && (
                      <div>
                        <dt>Pending version</dt>
                        <dd>
                          <bdi>{pending}</bdi>
                        </dd>
                      </div>
                    )}
                  </dl>
                  {pending && (
                    <p className="text-sm">
                      A pending version may still be uncertain. Activation
                      requires a stored provider confirmation.
                    </p>
                  )}
                  <div className="flex flex-wrap gap-2">
                    {!credential.revoked && (
                      <>
                        {pending ?
                          <Button
                            variant="outline"
                            className="text-text"
                            size="sm"
                            disabled={busy}
                            aria-label={`Finish activation for ${credential.label}`}
                            onClick={(event) =>
                              open(
                                { kind: "activate", credential },
                                event.currentTarget,
                              )
                            }
                          >
                            Finish activation
                          </Button>
                        : <Button
                            variant="outline"
                            className="text-text"
                            size="sm"
                            disabled={busy}
                            aria-label={`${active ? "Rotate key" : "Add key"} for ${credential.label}`}
                            onClick={(event) =>
                              open(
                                { kind: "rotate", credential },
                                event.currentTarget,
                              )
                            }
                          >
                            {active ? "Rotate key" : "Add key"}
                          </Button>
                        }
                        <Button
                          variant="outline"
                          className="text-text"
                          size="sm"
                          disabled={busy}
                          aria-label={`Revoke credential ${credential.label}`}
                          onClick={(event) =>
                            open(
                              { kind: "revoke", credential },
                              event.currentTarget,
                            )
                          }
                        >
                          Revoke credential
                        </Button>
                      </>
                    )}
                    {!credential.revoked && (
                      <Button
                        variant="outline"
                        className="text-text"
                        size="sm"
                        disabled={busy}
                        aria-expanded={assignmentsOpen}
                        aria-label={`Team assignments for ${credential.label}`}
                        onClick={() =>
                          setAssignmentId(
                            assignmentsOpen ? undefined : credential.id,
                          )
                        }
                      >
                        Team assignments
                      </Button>
                    )}
                  </div>
                  {assignmentsOpen && !credential.revoked && (
                    <PlatformCredentialAssignments
                      credential={credential}
                      session={session}
                      busy={busy}
                      routeAvailable={
                        routeAvailable && !routeInventory.isFetching
                      }
                      defaultRevision={defaultRevision}
                      allowManualTeamId={
                        routeInventory.isSuccess && !defaultRevision
                      }
                      rosterConflict={rosterConflict}
                      refreshDefault={refreshDefault}
                      refreshAssignmentRoster={refreshAssignmentRoster}
                      run={run}
                      denyAccess={onAccessDenied}
                    />
                  )}
                </li>
              );
            })}
          </ul>
        )}
        {inventory.hasNextPage && !inventory.isError && (
          <Button
            size="sm"
            variant="outline"
            className="text-text justify-self-start"
            disabled={busy}
            onClick={() => void inventory.fetchNextPage()}
          >
            {inventory.isFetchingNextPage ?
              "Loading…"
            : "Load more credentials"}
          </Button>
        )}
        {dialog && !inventory.isError && (
          <PlatformCredentialDialog
            action={dialog}
            registration={dialog.kind === "register" ? registration : undefined}
            registrationError={registrationError}
            register={register}
            discardRegistration={() => {
              setRegistration(undefined);
              setRegistrationError(undefined);
            }}
            close={() => setOpenDialog(undefined)}
            restoreFocus={() => {
              if (session.aborted) return;
              if (openerRef.current?.isConnected && !openerRef.current.disabled)
                openerRef.current.focus();
              else headingRef.current?.focus();
            }}
            routes={routes}
            routesLoading={routeInventory.isFetching}
            routesFailed={routeInventory.isError}
            session={session}
            run={run}
            saving={saving}
            inventoryLoading={inventory.isFetching}
            current={current}
          />
        )}
      </Card>
    </section>
  );
};
