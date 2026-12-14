// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { Button, Input, Label } from "@schmiedmayerlab/grove-design-system";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import {
  type RefObject,
  type SubmitEvent,
  useCallback,
  useId,
  useLayoutEffect,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";
import { ApiError, apiSessionSignal } from "@/lib/api/client";
import type { GroupInferenceRoute } from "@/lib/api/generated/types.gen";
import type { GroupRole } from "@/lib/auth/groupMemberships";
import {
  establishTeamInferenceConnection,
  isAccessDenied,
  prepareTeamInferenceConnection,
  readTeamInferenceRoutes,
  type RouteEvidence,
  sameTeamRouteEvidence,
} from "./teamInferenceCommand";
import { TeamInferenceSelection } from "./TeamInferenceSelection";

interface TeamSettingsProps {
  groupId: string;
  memberships: Record<string, GroupRole>;
}

export const TeamInferenceSettings = ({
  groupId,
  memberships,
}: TeamSettingsProps) => {
  const [authority] = useState(() => {
    const deny = new AbortController();
    const apiSession = apiSessionSignal();
    return {
      apiSession,
      deny,
      signal: AbortSignal.any([apiSession, deny.signal]),
    };
  });
  const subscribe = useCallback(
    (notify: () => void) => {
      authority.signal.addEventListener("abort", notify);
      return () => authority.signal.removeEventListener("abort", notify);
    },
    [authority.signal],
  );
  const snapshot = () => authority.signal.aborted;
  const denied = useSyncExternalStore(subscribe, snapshot, snapshot);
  const onDenied = () => authority.deny.abort();
  const id = useId();
  const queryClient = useQueryClient();
  const queryKey = ["team-inference-routes", groupId, id] as const;
  const inventory = useQuery({
    queryKey,
    enabled: !denied && !authority.signal.aborted,
    queryFn: async ({ signal }) => {
      const scope = AbortSignal.any([signal, authority.signal]);
      try {
        const result = await readTeamInferenceRoutes(
          groupId,
          memberships,
          scope,
        );
        if (!result && !scope.aborted) onDenied();
        return result;
      } catch (failure) {
        if (
          !scope.aborted &&
          (isAccessDenied(failure) ||
            (failure instanceof ApiError && failure.status === 404))
        )
          onDenied();
        throw failure;
      }
    },
    gcTime: 0,
    retry: false,
    networkMode: "always",
  });
  const data = inventory.data;
  const routes = inventory.isError ? null : data?.routes;
  if (
    denied ||
    authority.signal.aborted ||
    (data && memberships[data.teamName] !== "admin")
  )
    return (
      <p role="alert">
        You do not have access to this team’s inference settings.
      </p>
    );
  const canSubmit = () => {
    const latest = queryClient.getQueryState(queryKey);
    return (
      !authority.signal.aborted &&
      latest?.fetchStatus === "idle" &&
      latest.status === "success" &&
      !!routes &&
      latest.data === data
    );
  };
  return (
    <TeamInferenceConnections
      groupId={groupId}
      teamName={data?.teamName}
      routes={routes ?? []}
      apiSession={authority.apiSession}
      session={authority.signal}
      onDenied={onDenied}
      checkingRoutes={inventory.isFetching}
      routesUnavailable={!routes}
      canSubmit={canSubmit}
      refreshRoutes={inventory.refetch}
    />
  );
};

interface ConnectionsProps {
  groupId: string;
  teamName?: string;
  routes: GroupInferenceRoute[];
  apiSession: AbortSignal;
  session: AbortSignal;
  onDenied: () => void;
  checkingRoutes: boolean;
  routesUnavailable: boolean;
  canSubmit: () => boolean;
  refreshRoutes: () => Promise<unknown>;
}

type Establishment = NonNullable<
  ReturnType<typeof prepareTeamInferenceConnection>
>;
type Mode = "new" | "existing" | "created";
type PendingSetup = Establishment & { conflicted?: boolean };

const pendingSetups = new WeakMap<AbortSignal, Map<string, PendingSetup>>();

const outline = "text-text! hover:bg-bg-secondary-hover! hover:text-text!";
const primary =
  "bg-brand-800! hover:bg-brand-900! justify-self-start text-white!";

const TeamInferenceConnections = ({
  groupId,
  teamName,
  routes,
  apiSession,
  session,
  onDenied,
  checkingRoutes,
  routesUnavailable,
  canSubmit,
  refreshRoutes,
}: ConnectionsProps) => {
  const [mode, setMode] = useState<Mode>("new");
  const [observedRoute, setObservedRoute] = useState<RouteEvidence>();
  const [draft, setDraft] = useState("");
  const [loaded, setLoaded] = useState<{
    connectionId: string;
    lookup: number;
  }>();
  const team = groupId.toLowerCase();
  const [attempt, setAttempt] = useState(() =>
    pendingSetups.get(apiSession)?.get(team),
  );
  const rememberAttempt = (next: PendingSetup | undefined) => {
    let byTeam = pendingSetups.get(apiSession);
    if (!next) byTeam?.delete(team);
    else if (!apiSession.aborted) {
      if (!byTeam) {
        const scopes = new Map<string, PendingSetup>();
        pendingSetups.set(apiSession, scopes);
        apiSession.addEventListener("abort", () => scopes.clear(), {
          once: true,
        });
        byTeam = scopes;
      }
      byTeam.set(team, next);
    }
    setAttempt(next);
  };
  const [saving, setSaving] = useState(false);
  const [invalidLabel, setInvalidLabel] = useState(false);
  const operationRef = useRef<AbortController>(null);
  const createdRef = useRef<HTMLParagraphElement>(null);
  const routeRef = useRef<HTMLSelectElement>(null);
  const connectionRef = useRef<HTMLInputElement>(null);
  const refreshRoutesRef = useRef<HTMLButtonElement>(null);
  const recoveryRef = useRef<HTMLParagraphElement>(null);
  const focusRecoveryRef = useRef(false);
  const focusNewRouteRef = useRef(false);

  const activeAttempt = mode === "new" ? attempt : undefined;
  const evidence = activeAttempt?.body ?? observedRoute;
  const route =
    evidence && routes.find((item) => sameTeamRouteEvidence(item, evidence));
  const inventoryUncertain = checkingRoutes || routesUnavailable;
  const routeChanged = !inventoryUncertain && !!evidence && !route;
  const hasForm =
    mode === "existing" ||
    (mode === "new" && (routes.length > 0 || !!activeAttempt));
  if (routeChanged && mode === "new" && (draft || invalidLabel)) {
    setDraft("");
    setInvalidLabel(false);
  }

  useLayoutEffect(() => {
    const pageHidden = () => {
      operationRef.current?.abort();
      setSaving(false);
    };
    const restorePage = (event: PageTransitionEvent) => {
      if (event.persisted && !session.aborted) void refreshRoutes();
    };
    window.addEventListener("pagehide", pageHidden);
    window.addEventListener("pageshow", restorePage);
    return () => {
      operationRef.current?.abort();
      window.removeEventListener("pagehide", pageHidden);
      window.removeEventListener("pageshow", restorePage);
    };
  }, [session, refreshRoutes]);
  useLayoutEffect(() => {
    if (mode === "created") createdRef.current?.focus();
    else if (
      mode === "existing" &&
      connectionRef.current &&
      !connectionRef.current.disabled
    )
      connectionRef.current.focus();
    else if (hasForm && document.activeElement !== refreshRoutesRef.current)
      (recoveryRef.current ?? routeRef.current)?.focus();
  }, [mode, hasForm]);

  useLayoutEffect(() => {
    if (focusRecoveryRef.current && !saving) {
      focusRecoveryRef.current = false;
      recoveryRef.current?.focus();
    }
    if (focusNewRouteRef.current && !activeAttempt) {
      focusNewRouteRef.current = false;
      routeRef.current?.focus();
    }
  }, [activeAttempt, saving]);
  const changeMode = (next: "new" | "existing") => {
    setMode(next);
    setObservedRoute(undefined);
    setDraft("");
    setLoaded(undefined);
    setInvalidLabel(false);
  };

  const openExisting = () => {
    const lookupEvidence = attempt?.body ?? observedRoute;
    const reference =
      attempt?.connectionId ?? (mode === "created" ? loaded?.connectionId : "");
    changeMode("existing");
    setObservedRoute(lookupEvidence);
    setDraft(reference ?? "");
  };

  const submit = async (event: SubmitEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (session.aborted || saving || operationRef.current) return;
    if (mode === "existing") {
      setLoaded((previous) => ({
        connectionId: draft.toLowerCase(),
        lookup: (previous?.lookup ?? 0) + 1,
      }));
      return;
    }
    if (!route || !canSubmit() || mode !== "new" || attempt?.conflicted) return;

    const pending = attempt ?? prepareTeamInferenceConnection(route, draft);
    if (!pending) {
      setInvalidLabel(true);
      return;
    }
    const controller = new AbortController();
    operationRef.current = controller;
    const signal = AbortSignal.any([controller.signal, session]);
    rememberAttempt(pending);
    setInvalidLabel(false);
    setSaving(true);
    try {
      await establishTeamInferenceConnection(groupId, pending, signal);
      signal.throwIfAborted();
      setDraft("");
      rememberAttempt(undefined);
      setObservedRoute(route);
      setLoaded({ connectionId: pending.connectionId, lookup: 0 });
      setMode("created");
    } catch (error) {
      if (signal.aborted) return;
      if (isAccessDenied(error)) {
        onDenied();
      } else {
        if (error instanceof ApiError && error.status === 409)
          rememberAttempt({ ...pending, conflicted: true });
        focusRecoveryRef.current = true;
        void refreshRoutes();
      }
    } finally {
      operationRef.current = null;
      if (!signal.aborted) setSaving(false);
    }
  };

  let createAction = "Create a connection";
  if (mode === "created") createAction = "Add another connection";
  else if (attempt) createAction = "Return to connection setup";

  return (
    <section className="bg-bg-secondary border-border-secondary grid gap-4 rounded-lg border p-4 sm:p-5">
      {teamName && (
        <p className="text-text-secondary text-sm">
          Team <bdi>{teamName}</bdi>
        </p>
      )}
      {mode === "created" && (
        <div className="grid gap-2 text-sm">
          <p ref={createdRef} tabIndex={-1}>
            Connection created. Choose a credential to finish setup.
          </p>
          <p className="text-text-secondary wrap-anywhere">
            Connection ID <bdi>{loaded?.connectionId}</bdi>
          </p>
        </div>
      )}
      {!inventoryUncertain && routes.length === 0 && (
        <p role="status">No inference routes are available to this team.</p>
      )}
      {mode === "created" && routeChanged && routes.length > 0 && (
        <p role="status">
          The route changed. Open the connection with the current route to
          review setup.
        </p>
      )}
      {hasForm && (
        <ConnectionForm
          mode={mode}
          routes={routes}
          route={route}
          routeRef={routeRef}
          connectionRef={connectionRef}
          recoveryRef={recoveryRef}
          routeChanged={routeChanged}
          draft={activeAttempt?.body.label ?? draft}
          attemptId={activeAttempt?.connectionId}
          invalidLabel={invalidLabel}
          conflicted={!!activeAttempt?.conflicted}
          saving={saving}
          checkingRoutes={checkingRoutes}
          inventoryUncertain={inventoryUncertain}
          onSubmit={(event) => void submit(event)}
          onRoute={(routeId) => {
            setObservedRoute(routes.find((item) => item.routeId === routeId));
            if (mode === "new") {
              setDraft("");
              setInvalidLabel(false);
            }
          }}
          onDraft={(value) => {
            setDraft(value);
            setLoaded(undefined);
            setInvalidLabel(false);
          }}
        />
      )}
      {checkingRoutes && (
        <p role="status">Checking available inference routes…</p>
      )}
      {routesUnavailable && !checkingRoutes && (
        <p role="alert">Could not load available inference routes.</p>
      )}
      <div className="flex flex-wrap gap-2">
        <Button
          ref={refreshRoutesRef}
          type="button"
          variant="outline"
          className={outline}
          aria-disabled={checkingRoutes || saving}
          onClick={() => {
            if (!checkingRoutes && !saving) void refreshRoutes();
          }}
        >
          Refresh routes
        </Button>
        {mode !== "existing" && (
          <Button
            type="button"
            variant="outline"
            className={outline}
            disabled={saving || checkingRoutes || !teamName}
            onClick={openExisting}
          >
            Open an existing connection
          </Button>
        )}
        {mode !== "new" && (
          <Button
            type="button"
            variant="outline"
            className={outline}
            disabled={saving}
            onClick={() => changeMode("new")}
          >
            {createAction}
          </Button>
        )}
        {activeAttempt && !saving && (
          <Button
            type="button"
            variant="outline"
            className={outline}
            disabled={inventoryUncertain}
            onClick={() => {
              focusNewRouteRef.current = true;
              rememberAttempt(undefined);
              changeMode("new");
            }}
          >
            Start a new setup
          </Button>
        )}
      </div>
      {loaded && (
        <TeamInferenceSelection
          key={`${loaded.connectionId}:${loaded.lookup}`}
          groupId={groupId}
          connectionId={loaded.connectionId}
          route={route}
          apiSession={apiSession}
          session={session}
          onDenied={onDenied}
          saving={saving}
          setSaving={setSaving}
          checkingRoutes={checkingRoutes}
          canSubmit={canSubmit}
          refreshRoutes={refreshRoutes}
        />
      )}
    </section>
  );
};

interface ConnectionFormProps {
  mode: "new" | "existing";
  routes: GroupInferenceRoute[];
  route?: GroupInferenceRoute;
  routeRef: RefObject<HTMLSelectElement | null>;
  connectionRef: RefObject<HTMLInputElement | null>;
  recoveryRef: RefObject<HTMLParagraphElement | null>;
  routeChanged: boolean;
  draft: string;
  attemptId?: string;
  invalidLabel: boolean;
  conflicted: boolean;
  saving: boolean;
  checkingRoutes: boolean;
  inventoryUncertain: boolean;
  onSubmit: (event: SubmitEvent<HTMLFormElement>) => void;
  onRoute: (routeId: string) => void;
  onDraft: (value: string) => void;
}

const ConnectionForm = ({
  mode,
  routes,
  route,
  routeRef,
  connectionRef,
  recoveryRef,
  routeChanged,
  draft,
  attemptId,
  invalidLabel,
  conflicted,
  saving,
  checkingRoutes,
  inventoryUncertain,
  onSubmit,
  onRoute,
  onDraft,
}: ConnectionFormProps) => {
  const id = useId();
  const existing = mode === "existing";
  const busy = saving || checkingRoutes;
  const controlsDisabled = saving || inventoryUncertain;
  const retryBlocked = conflicted || routeChanged;
  const connectionDisabled =
    saving || (!existing && (!route || controlsDisabled || !!attemptId));
  let recoveryMessage =
    "Could not confirm creation. Retry this setup or look up connection";
  if (inventoryUncertain)
    recoveryMessage =
      "Could not confirm creation. Check routes before retrying setup for connection";
  else if (retryBlocked)
    recoveryMessage =
      "The setup could not be confirmed with the current route. You can look up connection";

  let action = "Create connection";
  if (existing) action = "Load connection";
  else if (saving) action = "Creating connection…";
  else if (attemptId) action = "Retry connection setup";

  return (
    <form className="grid gap-2" aria-busy={busy} onSubmit={onSubmit}>
      <Label htmlFor={id + "-route"}>Inference route</Label>
      <select
        id={id + "-route"}
        ref={routeRef}
        className="border-border bg-bg text-text w-full min-w-0 rounded-md border px-3 py-2 text-sm"
        value={route?.routeId ?? ""}
        required={!existing}
        disabled={controlsDisabled || !!attemptId || routes.length === 0}
        onChange={(event) => onRoute(event.target.value)}
      >
        <option value="">Choose a route</option>
        {routes.map((item) => {
          const duplicateModel = routes.some(
            (other) => other !== item && other.model === item.model,
          );
          return (
            <option key={item.routeId} value={item.routeId}>
              {item.model}
              {duplicateModel ? ` (${item.routeId})` : ""}
              {item.defaultGrant ? " (default)" : ""}
            </option>
          );
        })}
      </select>
      <Label htmlFor={id + "-connection"}>
        {existing ? "Connection ID" : "Connection label"}
      </Label>
      <Input
        id={id + "-connection"}
        key={mode}
        ref={connectionRef}
        value={draft}
        onChange={(event) => onDraft(event.target.value)}
        required
        disabled={connectionDisabled}
        maxLength={existing ? 36 : 120}
        pattern={
          existing ?
            "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
          : undefined
        }
        aria-invalid={invalidLabel || undefined}
        aria-describedby={invalidLabel ? id + "-error" : undefined}
        autoComplete="off"
        spellCheck={false}
        dir={existing ? "ltr" : "auto"}
      />
      {invalidLabel && (
        <p id={id + "-error"} role="alert" className="text-sm">
          Enter a label of one to 120 UTF-8 bytes.
        </p>
      )}
      {attemptId && !saving && (
        <p
          ref={recoveryRef}
          tabIndex={-1}
          role="status"
          className="text-sm wrap-anywhere"
        >
          {recoveryMessage} <bdi>{attemptId}</bdi>.
        </p>
      )}
      {routeChanged && !attemptId && (
        <p role="status">The route changed. Choose a route again.</p>
      )}
      <Button
        type="submit"
        className={primary}
        disabled={
          existing ? connectionDisabled : (
            !route || controlsDisabled || retryBlocked
          )
        }
      >
        {action}
      </Button>
    </form>
  );
};
