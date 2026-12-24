// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { Button, Label } from "@schmiedmayerlab/grove-design-system";
import {
  hashKey,
  keepPreviousData,
  useQuery,
  useQueryClient,
} from "@tanstack/react-query";
import { useId, useLayoutEffect, useMemo, useRef, useState } from "react";
import { ApiError } from "@/lib/api/client";
import type { GroupInferenceRoute } from "@/lib/api/generated/types.gen";
import { zInferenceCredentialInput } from "@/lib/api/generated/zod.gen";
import {
  bindCredentialRetry,
  isAccessDenied,
  readTeamInferenceSelection,
  teamInferenceRotationRetries,
  teamKeyReceiptMessage,
  writeTeamInferenceKey,
  writeTeamInferenceSelection,
} from "./teamInferenceCommand";
import { TeamInferenceKeyInput } from "./TeamInferenceKeyInput";

interface SelectionProps {
  groupId: string;
  connectionId: string;
  route?: GroupInferenceRoute;
  apiSession: AbortSignal;
  session: AbortSignal;
  onDenied: () => void;
  saving: boolean;
  setSaving: (saving: boolean) => void;
  checkingRoutes: boolean;
  canSubmit: () => boolean;
  refreshRoutes: () => Promise<unknown>;
}

type Selection = Awaited<ReturnType<typeof readTeamInferenceSelection>>;
type Action = "select-assignment" | "select-team" | "save-key";

export const TeamInferenceSelection = ({
  groupId,
  connectionId,
  route,
  apiSession,
  session,
  onDenied,
  saving,
  setSaving,
  checkingRoutes,
  canSubmit,
  refreshRoutes,
}: SelectionProps) => {
  const id = useId();
  const queryClient = useQueryClient();
  const queryKey = [
    "team-inference-selection",
    groupId,
    connectionId,
    id,
    route,
  ] as const;
  const queryHash = hashKey(queryKey);
  const receiptScope = useMemo(
    () => Symbol(),
    // eslint-disable-next-line @eslint-react/exhaustive-deps -- Every query or session change starts a new receipt lifetime.
    [apiSession, session, queryClient, queryHash],
  );
  const details = useQuery({
    queryKey,
    queryFn: async ({ signal }) => {
      const scope = AbortSignal.any([signal, session]);
      try {
        return await readTeamInferenceSelection(
          groupId,
          connectionId,
          route,
          scope,
        );
      } catch (failure) {
        if (!scope.aborted && isAccessDenied(failure)) onDenied();
        return null;
      }
    },
    placeholderData: keepPreviousData,
    gcTime: 0,
    retry: false,
    networkMode: "always",
  });
  const { refetch: refreshConnection } = details;
  const [choice, setChoice] = useState<{ id: string; snapshot: Selection }>();
  const [confirmedTeam, setConfirmedTeam] = useState<Selection>();
  const [message, setMessage] = useState<{ text: string; error?: boolean }>();
  const [receipt, setReceipt] = useState<{ version: string; scope: symbol }>();
  if (receipt && receipt.scope !== receiptScope) setReceipt(undefined);

  const activeReceiptScopeRef = useRef<symbol>(null);
  useLayoutEffect(() => {
    activeReceiptScopeRef.current = receiptScope;
    const clearReceipt = () => setReceipt(undefined);
    apiSession.addEventListener("abort", clearReceipt);
    session.addEventListener("abort", clearReceipt);
    return () => {
      activeReceiptScopeRef.current = null;
      apiSession.removeEventListener("abort", clearReceipt);
      session.removeEventListener("abort", clearReceipt);
    };
  }, [apiSession, session, receiptScope]);

  const operationRef = useRef<AbortController>(null);
  const keyInputRef = useRef<HTMLInputElement>(null);
  const messageRef = useRef<HTMLParagraphElement>(null);
  const focusResultRef = useRef(false);
  useLayoutEffect(() => {
    const clearKey = () => {
      if (keyInputRef.current) keyInputRef.current.value = "";
    };
    const hidden = () => {
      if (document.visibilityState === "hidden") clearKey();
    };
    const leavePage = () => {
      clearKey();
      operationRef.current?.abort();
    };
    const restorePage = (event: PageTransitionEvent) => {
      if (!event.persisted || session.aborted) return;
      setChoice(undefined);
      setConfirmedTeam(undefined);
      setReceipt(undefined);
      void Promise.all([refreshRoutes(), refreshConnection()]);
    };
    session.addEventListener("abort", clearKey);
    window.addEventListener("pagehide", leavePage);
    window.addEventListener("pageshow", restorePage);
    document.addEventListener("visibilitychange", hidden);
    return () => {
      clearKey();
      operationRef.current?.abort();
      session.removeEventListener("abort", clearKey);
      window.removeEventListener("pagehide", leavePage);
      window.removeEventListener("pageshow", restorePage);
      document.removeEventListener("visibilitychange", hidden);
    };
  }, [session, refreshConnection, refreshRoutes]);

  const state = details.isPlaceholderData ? undefined : details.data;
  const latestSelection = details.isSuccess ? state : undefined;
  const messageText =
    message?.text ??
    ((
      receipt?.scope === receiptScope && !apiSession.aborted && !session.aborted
    ) ?
      teamKeyReceiptMessage(receipt.version, latestSelection)
    : undefined);
  const label = details.data?.label;
  const busy = saving || checkingRoutes || details.isFetching;
  useLayoutEffect(() => {
    if (busy && keyInputRef.current) keyInputRef.current.value = "";
  }, [busy]);
  useLayoutEffect(() => {
    if (!busy && messageText && focusResultRef.current) {
      focusResultRef.current = false;
      messageRef.current?.focus();
    }
  }, [busy, messageText]);

  const source = choice?.snapshot === state ? choice?.id : undefined;
  const eligible = state?.availability === "eligible" ? state : undefined;
  const assignment = eligible?.choices.find((item) => item.id === source);
  const differentAssignment =
    assignment &&
    (assignment.id !== eligible?.selected?.id ||
      assignment.versionId !== eligible.selected.versionId);
  // A revoked pin is intentionally absent from GET. Explicitly select the
  // team credential before offering a key if an opaque epoch is all we have.
  const confirmTeam =
    !!eligible?.supportsTeamOwnedCredential &&
    (!!eligible.selected ||
      (!!eligible.epoch &&
        !eligible.teamKeyVersion &&
        confirmedTeam !== eligible));
  const allowKey = !!eligible?.supportsTeamOwnedCredential && !confirmTeam;
  const current = () => {
    const latest = queryClient.getQueryState(queryKey);
    return (
      canSubmit() &&
      !session.aborted &&
      latest?.fetchStatus === "idle" &&
      latest.data === state
    );
  };

  const rotateKey = async (
    route: GroupInferenceRoute,
    credential: string,
    signal: AbortSignal,
  ) => {
    const scope = JSON.stringify([
      groupId.toLowerCase(),
      connectionId,
      route.routeId,
      route.routeGeneration,
      route.evidenceSHA256,
      eligible?.epoch,
    ]);
    const retries = teamInferenceRotationRetries(apiSession);
    const pending = retries.get(scope) ?? new Set();
    const retry = await bindCredentialRetry(scope, credential, pending);
    if (signal.aborted || !current()) return;
    pending.add(retry);
    retries.set(scope, pending);
    const version = await writeTeamInferenceKey(
      groupId,
      connectionId,
      credential,
      retry.id,
      signal,
    );
    pending.delete(retry);
    if (pending.size === 0) retries.delete(scope);
    return version;
  };

  const reportFailure = (failure: unknown, action: Action) => {
    if (isAccessDenied(failure)) {
      onDenied();
      return;
    }
    let text =
      action === "save-key" ?
        "Could not confirm the key was saved. Review the connection before retrying with the same key."
      : "Could not confirm the selection. Review the current choices and try again.";
    if (failure instanceof ApiError && failure.status === 409)
      text =
        "The credential selection changed. Review the current choices and try again.";
    setMessage({ error: true, text });
  };

  const refresh = async (
    signal: AbortSignal,
    confirmation: { epoch: string | undefined } | undefined,
  ) => {
    const cancelled = () => signal.aborted;
    if (cancelled()) return;
    setChoice(undefined);
    const result = await refreshConnection();
    const data = result.isSuccess ? result.data : undefined;
    if (cancelled()) return;
    if (
      confirmation &&
      data?.availability === "eligible" &&
      data.epoch === confirmation.epoch &&
      !data.selected
    )
      setConfirmedTeam(data);
    setSaving(false);
  };

  const submit = async (action: Action) => {
    if (!route || !eligible || busy || operationRef.current || !current())
      return;
    const actionAllowed = {
      "select-assignment": differentAssignment,
      "select-team": confirmTeam,
      "save-key": allowKey,
    };
    if (!actionAllowed[action]) return;
    setReceipt(undefined);

    const input = action === "save-key" ? keyInputRef.current : null;
    const credential = input?.value;
    if (
      action === "save-key" &&
      !zInferenceCredentialInput.safeParse(credential).success
    ) {
      setMessage({ text: "Enter an API key without spaces.", error: true });
      return;
    }
    if (input) input.value = "";

    const controller = new AbortController();
    operationRef.current = controller;
    const signal = AbortSignal.any([controller.signal, session]);
    setSaving(true);
    focusResultRef.current = true;
    setMessage(undefined);
    let confirmation: { epoch: string | undefined } | undefined;
    let receiptVersion: string | undefined;
    try {
      if (credential) {
        receiptVersion = await rotateKey(route, credential, signal);
      } else {
        const epoch = await writeTeamInferenceSelection(
          groupId,
          connectionId,
          eligible.epoch,
          action === "select-assignment" ? assignment : undefined,
          signal,
        );
        if (action === "select-team") confirmation = { epoch };
        if (!signal.aborted)
          setMessage({ text: "Credential selection saved." });
      }
    } catch (failure) {
      if (!signal.aborted) reportFailure(failure, action);
    } finally {
      await refresh(signal, confirmation);
      if (
        receiptVersion &&
        !signal.aborted &&
        !apiSession.aborted &&
        activeReceiptScopeRef.current === receiptScope
      )
        setReceipt({ version: receiptVersion, scope: receiptScope });
      operationRef.current = null;
    }
  };

  const keyAction =
    eligible?.teamKeyVersion ? "Replace API key" : "Install API key";

  return (
    <div
      className="border-border-secondary grid gap-3 border-t pt-4"
      aria-busy={busy}
    >
      {label && (
        <h2 className="text-text font-medium wrap-anywhere">
          <bdi>{label}</bdi>
        </h2>
      )}
      {!label && details.isFetching && <p role="status">Loading connection…</p>}
      {!state && !details.isFetching && (
        <p role="alert">Could not load this connection.</p>
      )}
      {state?.availability === "choices-unavailable" && (
        <p role="alert">
          Could not load credential choices for this connection.
        </p>
      )}
      {state?.availability === "disabled" && (
        <p role="status">This connection is disabled.</p>
      )}
      {state?.availability === "route-unavailable" && (
        <p role="status">
          A current matching route is required to manage credentials.
        </p>
      )}
      {state?.availability === "route-changed" && (
        <p role="status">
          The current route information does not match this connection.
        </p>
      )}
      {eligible?.selected && (
        <p className="text-text-secondary text-sm wrap-anywhere">
          Selected assigned key <bdi>{eligible.selected.label}</bdi>
        </p>
      )}
      {!!eligible?.choices.length && eligible.teamKeyVersion && (
        <p className="text-text-secondary text-sm">
          Team-owned API key installed.
        </p>
      )}
      {messageText && (
        <p
          ref={messageRef}
          tabIndex={-1}
          role={message?.error ? "alert" : "status"}
          className="text-sm"
        >
          {messageText}
        </p>
      )}
      {eligible && eligible.choices.length > 0 && (
        <form
          className="grid gap-2"
          onSubmit={(event) => {
            event.preventDefault();
            void submit("select-assignment");
          }}
        >
          <Label htmlFor={`${id}-choice`}>Assigned key</Label>
          <select
            id={`${id}-choice`}
            className="border-border bg-bg text-text w-full min-w-0 rounded-md border px-3 py-2 text-sm"
            value={source ?? ""}
            onChange={(event) =>
              setChoice({ id: event.target.value, snapshot: eligible })
            }
            disabled={busy}
            required
          >
            <option value="">Choose an assigned key</option>
            {eligible.choices.map((item, index, choices) => (
              <option key={item.id} value={item.id}>
                {item.label}
                {(
                  choices.some(
                    (other) =>
                      other.id !== item.id && other.label === item.label,
                  )
                ) ?
                  ` (${index + 1})`
                : ""}
                {(
                  eligible.selected?.id === item.id &&
                  eligible.selected.versionId !== item.versionId
                ) ?
                  " (updated version)"
                : ""}
              </option>
            ))}
          </select>
          <Button
            type="submit"
            disabled={busy || !differentAssignment}
            className="bg-brand-800! hover:bg-brand-900! justify-self-start text-white!"
          >
            {saving ? "Saving…" : "Save credential selection"}
          </Button>
        </form>
      )}
      {confirmTeam && (
        <>
          <p className="text-text-secondary text-sm">
            Select the team-owned credential before installing a key. Authoring
            may remain unavailable until the key is installed.
          </p>
          <Button
            type="button"
            disabled={busy}
            className="bg-brand-800! hover:bg-brand-900! justify-self-start text-white!"
            onClick={() => void submit("select-team")}
          >
            {saving ? "Saving…" : "Use team-owned credential"}
          </Button>
        </>
      )}
      {allowKey && (
        <form
          className="grid gap-2"
          onSubmit={(event) => {
            event.preventDefault();
            void submit("save-key");
          }}
        >
          <Label htmlFor={`${id}-key`}>Team-owned API key</Label>
          <TeamInferenceKeyInput
            key={eligible.epoch}
            id={`${id}-key`}
            inputRef={keyInputRef}
            disabled={busy}
          />
          <Button
            type="submit"
            disabled={busy}
            className="bg-brand-800! hover:bg-brand-900! justify-self-start text-white!"
          >
            {saving ? "Saving…" : keyAction}
          </Button>
        </form>
      )}
      <Button
        type="button"
        variant="outline"
        className="text-text! hover:bg-bg-secondary-hover! hover:text-text! justify-self-start"
        aria-disabled={busy}
        onClick={() => {
          if (busy) return;
          if (keyInputRef.current) keyInputRef.current.value = "";
          setChoice(undefined);
          setConfirmedTeam(undefined);
          void Promise.all([refreshRoutes(), refreshConnection()]);
        }}
      >
        Refresh route and connection
      </Button>
    </div>
  );
};
