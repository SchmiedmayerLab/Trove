// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import {
  Button,
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
  Input,
  Label,
} from "@schmiedmayerlab/grove-design-system";
import {
  type SubmitEvent,
  useCallback,
  useId,
  useLayoutEffect,
  useRef,
  useState,
} from "react";
import {
  activateConfirmedPlatformInferenceCredential,
  revokePlatformInferenceCredential,
  rotatePlatformInferenceCredential,
} from "@/lib/api/generated/sdk.gen";
import type {
  InferenceCredentialRoute,
  PlatformInferenceCredentialMetadata,
} from "@/lib/api/generated/types.gen";
import { zInferenceCredentialInput } from "@/lib/api/generated/zod.gen";
import {
  credentialWriteRequest,
  type InventoryRoute,
  matchesReviewedRoute,
  reviewedRoute,
  type RunCredentialWrite,
} from "./platformCredentialApi";

export type CredentialAction =
  | { kind: "register" }
  | {
      kind: "rotate" | "activate" | "revoke";
      credential: PlatformInferenceCredentialMetadata;
    };

export interface RegistrationAttempt {
  credentialId: string;
  route: InferenceCredentialRoute;
  label: string;
}

const details = {
  register: {
    title: "Register credential",
    description:
      "Choose the reviewed inference route and label. Then add a provider key from the inventory.",
  },
  rotate: {
    title: "Install a credential version",
    description:
      "This sends the key to the vault and activates the new version if the provider confirms the write.",
  },
  activate: {
    title: "Finish credential activation",
    description:
      "Activate this pending version if the provider has confirmed it. This uses the stored receipt.",
  },
  revoke: {
    title: "Revoke credential",
    description:
      "This disables the credential and its team assignments. Later credentials that use the same carried key are revoked as well.",
  },
} as const;

const RegistrationDetails = ({
  registration,
}: {
  registration: RegistrationAttempt;
}) => (
  <dl className="[&_dt]:text-text-secondary grid gap-2 text-sm [&_dd]:wrap-anywhere">
    <div>
      <dt>Credential label</dt>
      <dd>
        <bdi>{registration.label}</bdi>
      </dd>
    </div>
    <div>
      <dt>Inference route</dt>
      <dd>
        <bdi>{registration.route.routeId}</bdi>, generation{" "}
        <bdi>{registration.route.routeGeneration}</bdi>
      </dd>
    </div>
    <div>
      <dt>Credential ID</dt>
      <dd>
        <bdi className="font-mono">{registration.credentialId}</bdi>
      </dd>
    </div>
  </dl>
);

export const PlatformCredentialDialog = ({
  action,
  registration,
  registrationError,
  register,
  discardRegistration,
  close,
  restoreFocus,
  routes,
  routesLoading,
  routesFailed,
  session,
  run,
  saving,
  inventoryLoading,
  current,
}: {
  action: CredentialAction;
  registration: RegistrationAttempt | undefined;
  registrationError: string | undefined;
  register: (attempt: RegistrationAttempt) => void;
  discardRegistration: () => void;
  close: () => void;
  restoreFocus: () => void;
  routes: InventoryRoute[];
  routesLoading: boolean;
  routesFailed: boolean;
  session: AbortSignal;
  run: RunCredentialWrite;
  saving: boolean;
  inventoryLoading: boolean;
  current: boolean;
}) => {
  const id = useId();
  const keyRef = useRef<HTMLInputElement>(null);
  const clearKey = useCallback(() => {
    if (keyRef.current) keyRef.current.value = "";
  }, []);
  const attachKeyInput = useCallback(
    (input: HTMLInputElement | null) => {
      clearKey();
      keyRef.current = input;
    },
    [clearKey],
  );
  const [selection, setSelection] = useState<{
    route: InferenceCredentialRoute;
    inventory: InventoryRoute[];
  }>();
  const labelRef = useRef<HTMLInputElement>(null);
  const [validation, setValidation] = useState<string>();
  const { kind } = action;
  const credential = "credential" in action ? action.credential : undefined;
  const addingKey = kind === "rotate" && !credential?.activeVersionId;
  const title = addingKey ? "Add provider key" : details[kind].title;
  const submitLabel = registration ? "Retry same registration" : title;
  const needsRoute = kind !== "revoke";
  const reviewed = credential?.route ?? registration?.route;
  const routeAvailable = routes.some((route) =>
    reviewed ? matchesReviewedRoute(route, reviewed) : route.active,
  );
  const selectedRoute =
    selection?.inventory === routes && !routesLoading && !routesFailed ?
      selection.route
    : undefined;
  if (selection && !selectedRoute) setSelection(undefined);

  useLayoutEffect(() => {
    const clearWhenHidden = () => {
      if (document.visibilityState === "hidden") clearKey();
    };
    if (session.aborted) clearKey();
    clearWhenHidden();
    session.addEventListener("abort", clearKey);
    document.addEventListener("visibilitychange", clearWhenHidden);
    // Clear the input before the browser can preserve the page for Back.
    window.addEventListener("pagehide", clearKey);
    return () => {
      clearKey();
      session.removeEventListener("abort", clearKey);
      document.removeEventListener("visibilitychange", clearWhenHidden);
      window.removeEventListener("pagehide", clearKey);
    };
  }, [clearKey, session]);

  const reviewInvalid =
    !current || (needsRoute && (routesFailed || !routeAvailable));
  useLayoutEffect(() => {
    if (reviewInvalid) clearKey();
  }, [clearKey, reviewInvalid]);

  const blocked =
    saving ||
    inventoryLoading ||
    reviewInvalid ||
    (needsRoute && routesLoading);
  const dismiss = () => {
    if (saving) return;
    clearKey();
    close();
  };
  const submit = (event: SubmitEvent<HTMLFormElement>) => {
    event.preventDefault();
    const input = keyRef.current;
    const key = input?.value;
    clearKey();
    if (blocked || session.aborted) return;
    setValidation(undefined);

    if (kind === "register") {
      if (registration) {
        register(registration);
        return;
      }
      const label = labelRef.current?.value.trim() ?? "";
      if (
        !selectedRoute ||
        !label ||
        new TextEncoder().encode(label).length > 120
      ) {
        setValidation(
          "Choose a route and enter a label of up to 120 UTF-8 bytes.",
        );
        return;
      }
      register({
        credentialId: crypto.randomUUID(),
        route: selectedRoute,
        label,
      });
      return;
    }

    if (!credential) return;
    const path = { credentialId: credential.id };
    const body = {
      route: credential.route,
      expectedVersionId: credential.activeVersionId,
    };
    if (kind === "rotate") {
      if (
        !zInferenceCredentialInput.safeParse(key).success ||
        key === undefined
      ) {
        setValidation(
          "Enter a provider key of up to 4,096 printable ASCII characters without spaces.",
        );
        return;
      }
      const versionId = crypto.randomUUID();
      // Send directly to the SDK. React Query tracks only inventory and assignments.
      run(
        (signal) =>
          rotatePlatformInferenceCredential({
            ...credentialWriteRequest(signal),
            path: { ...path, versionId },
            body: { ...body, credential: key },
          }),
        {
          reviewed: credential.route,
          versionAttempt: {
            credentialId: credential.id,
            versionId: versionId.toLowerCase(),
          },
          complete: close,
        },
      );
    } else if (kind === "activate" && credential.pendingVersionId) {
      const versionId = credential.pendingVersionId;
      run(
        (signal) =>
          activateConfirmedPlatformInferenceCredential({
            ...credentialWriteRequest(signal),
            path: { ...path, versionId },
            body,
          }),
        {
          reviewed: credential.route,
          versionAttempt: {
            credentialId: credential.id,
            versionId: versionId.toLowerCase(),
          },
          complete: close,
        },
      );
    } else if (kind === "revoke") {
      run(
        (signal) =>
          revokePlatformInferenceCredential({
            ...credentialWriteRequest(signal),
            path,
            body: {
              route: credential.route,
              expectedActiveVersionId: credential.activeVersionId,
              expectedPendingVersionId: credential.pendingVersionId,
            },
          }),
        {
          success: "Credential revoked.",
          complete: close,
          conflictMessage:
            "The credential changed. Review the refreshed inventory and confirm revocation again.",
        },
      );
    }
  };

  return (
    <Dialog
      open
      onOpenChange={(open) => {
        if (!open) dismiss();
      }}
    >
      <DialogContent
        onCloseAutoFocus={(event) => {
          event.preventDefault();
          restoreFocus();
        }}
      >
        <DialogHeader>
          <DialogTitle>{title}</DialogTitle>
          <DialogDescription>{details[kind].description}</DialogDescription>
        </DialogHeader>
        <form
          className="grid gap-4"
          onSubmit={submit}
          aria-busy={
            saving || inventoryLoading || (needsRoute && routesLoading)
          }
        >
          {credential && (
            <div className="text-sm wrap-anywhere">
              <p>
                <bdi>{credential.label}</bdi>
              </p>
              {(kind === "activate" || kind === "revoke") && (
                <>
                  <p>
                    Active version{" "}
                    <bdi>{credential.activeVersionId ?? "None"}</bdi>
                  </p>
                  <p>
                    Pending version{" "}
                    <bdi>{credential.pendingVersionId ?? "None"}</bdi>
                  </p>
                </>
              )}
            </div>
          )}
          {kind === "register" && !registration && (
            <>
              <div className="grid gap-1.5">
                <Label htmlFor={`${id}-route`}>Inference route</Label>
                <select
                  id={`${id}-route`}
                  className="bg-bg text-text border-border focus-visible:ring-border-focus min-h-9 w-full rounded-md border px-2 text-sm focus-visible:ring-2 disabled:opacity-50"
                  value={selectedRoute?.routeId ?? ""}
                  onChange={(event) => {
                    const route = routes.find(
                      (item) =>
                        item.active &&
                        item.routeId === event.currentTarget.value,
                    );
                    setSelection(
                      route ?
                        { route: reviewedRoute(route), inventory: routes }
                      : undefined,
                    );
                  }}
                  disabled={blocked}
                  required
                >
                  <option value="">Choose an inference route</option>
                  {routes
                    .filter((route) => route.active)
                    .map((route) => (
                      <option key={route.routeId} value={route.routeId}>
                        {route.model} ({route.routeId}, generation{" "}
                        {route.routeGeneration})
                      </option>
                    ))}
                </select>
              </div>
              <div className="grid gap-1.5">
                <Label htmlFor={`${id}-label`}>Credential label</Label>
                <Input
                  id={`${id}-label`}
                  ref={labelRef}
                  required
                  maxLength={120}
                  disabled={blocked}
                />
              </div>
            </>
          )}
          {registration && <RegistrationDetails registration={registration} />}
          {kind === "register" && registrationError && (
            <p role="alert">{registrationError}</p>
          )}
          {kind === "rotate" && (
            <div className="grid gap-1.5">
              <Label htmlFor={`${id}-key`}>Provider API key</Label>
              <Input
                id={`${id}-key`}
                ref={attachKeyInput}
                type="password"
                autoComplete="off"
                spellCheck={false}
                autoCapitalize="none"
                dir="ltr"
                required
                maxLength={4096}
                pattern={"[\\x21-\\x7e]+"}
                disabled={blocked}
              />
            </div>
          )}
          {validation && <p role="alert">{validation}</p>}
          {!current && (
            <p role="alert">
              The credential changed. Close this dialog and review the
              inventory.
            </p>
          )}
          {needsRoute && routesLoading && (
            <p role="status">Checking reviewed routes…</p>
          )}
          {needsRoute &&
            !routesLoading &&
            (routesFailed || !routeAvailable) && (
              <p role="alert">
                {routesFailed ?
                  "Could not load reviewed inference routes."
                : "No matching active reviewed route is available."}
              </p>
            )}
          <DialogFooter>
            {registration &&
              !routeAvailable &&
              !routesLoading &&
              !routesFailed && (
                <Button
                  type="button"
                  variant="outline"
                  className="text-text"
                  disabled={saving}
                  onClick={discardRegistration}
                >
                  Discard retry
                </Button>
              )}
            <Button
              type="button"
              variant="outline"
              className="text-text"
              disabled={saving}
              onClick={dismiss}
            >
              {registration ? "Close registration" : "Cancel"}
            </Button>
            <Button
              type="submit"
              variant={kind === "revoke" ? "destructive" : "default"}
              disabled={
                blocked ||
                (kind === "register" && !registration && !selectedRoute)
              }
            >
              {saving ? "Saving…" : submitLabel}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
};
