// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import type Keycloak from "keycloak-js";
import { apiSessionSignal, setAccessTokenProvider } from "../api/client";
import { closeStudyExportBrowserDownloadSession } from "../api/generated/sdk.gen";
import { parseGroupMemberships, type GroupRole } from "./groupMemberships";

const signOutTimeoutMs = 10_000;
const renewalTimeoutMs = 10_000;

export interface AuthUser {
  name: string;
  email: string;
  groupMemberships: Record<string, GroupRole>;
}

export type SessionKeycloak = Pick<
  Keycloak,
  | "authenticated"
  | "clientId"
  | "token"
  | "tokenParsed"
  | "isTokenExpired"
  | "updateToken"
  | "clearToken"
  | "onAuthSuccess"
  | "onAuthError"
  | "onAuthLogout"
  | "onAuthRefreshSuccess"
  | "onAuthRefreshError"
  | "onTokenExpired"
>;

const strings = (value: unknown): string[] | null => {
  if (value === undefined) return [];
  if (!Array.isArray(value) || !value.every((item) => typeof item === "string"))
    return null;
  // eslint-disable-next-line sonarjs/no-alphabetical-sort -- Claim identifiers need exact, locale-independent ordering.
  return [...new Set(value)].sort();
};

const snapshot = (keycloak: SessionKeycloak) => {
  const token = keycloak.tokenParsed;
  if (
    !keycloak.authenticated ||
    typeof keycloak.token !== "string" ||
    !keycloak.token ||
    !token ||
    typeof token.iss !== "string" ||
    !token.iss ||
    typeof token.sub !== "string" ||
    !token.sub ||
    !keycloak.clientId ||
    token.azp !== keycloak.clientId ||
    typeof token.sid !== "string" ||
    !token.sid ||
    new TextEncoder().encode(token.sid).length > 255
  )
    return null;
  const groups = strings(token.groups);
  const audience = strings(
    typeof token.aud === "string" ? [token.aud] : token.aud,
  );
  const realm: unknown = token.realm_access;
  let realmRoles: unknown;
  if (realm !== undefined) {
    if (!realm || typeof realm !== "object" || !("roles" in realm)) return null;
    realmRoles = realm.roles;
  }
  const roles = strings(realmRoles);
  // The API authorizes with the top-level roles claim. Older sessions can omit it.
  const apiRoles = token.roles === undefined ? undefined : strings(token.roles);
  if (!groups || !audience?.length || !roles || apiRoles === null) return null;
  const fullName = [token.given_name, token.family_name]
    .filter(
      (part: unknown): part is string =>
        typeof part === "string" && part.length > 0,
    )
    .join(" ");
  const preferredName =
    typeof token.preferred_username === "string" ?
      token.preferred_username
    : "";
  const user: AuthUser = {
    name: fullName || preferredName || "User",
    email: typeof token.email === "string" ? token.email : "",
    groupMemberships: parseGroupMemberships(groups),
  };
  return {
    accessToken: keycloak.token,
    sessionID: token.sid,
    authority: JSON.stringify([
      token.iss,
      token.sub,
      token.azp,
      token.sid,
      audience,
      roles,
      apiRoles,
      groups,
    ]),
    user,
  };
};

interface SessionCallbacks {
  clearCache: () => void;
  onUser: (user: AuthUser | null) => void;
  onEnded: () => void;
  onExpired: () => void;
}

// Keycloak's expiry timer captures its handler. Its refresh completion calls
// the installed handlers after mutating the instance's credentials.
const createLifetime = (keycloak: SessionKeycloak) => {
  let callbacks: SessionCallbacks | undefined;
  let accepted: string | undefined;
  let acceptedSessionID: string | undefined;
  let ended = false;
  let expired = false;
  let allowAutomaticRecovery = true;
  let renewal: Promise<string | undefined> | undefined;
  let renewalDeadline: ReturnType<typeof setTimeout> | undefined;
  let sessionSignal = apiSessionSignal();

  const end = () => {
    if (sessionSignal.aborted) return;
    const currentSessionID: unknown = keycloak.tokenParsed?.sid;
    const replacement =
      acceptedSessionID !== undefined &&
      typeof currentSessionID === "string" &&
      currentSessionID.length > 0 &&
      currentSessionID !== acceptedSessionID;
    if (ended) {
      // Keycloak can complete an old refresh after clearToken(). Access is
      // already detached, so a failed clear leaves nothing to handle here.
      if (!replacement && keycloak.token)
        keycloak.clearToken().catch(() => undefined);
      return;
    }
    ended = true;
    accepted = undefined;
    clearTimeout(renewalDeadline);
    renewalDeadline = undefined;
    sessionSignal = setAccessTokenProvider(undefined);
    // Keycloak clears its token asynchronously; requests already lost access,
    // so a failed clear must not surface as an unhandled rejection.
    if (!replacement) keycloak.clearToken().catch(() => undefined);
    callbacks?.onUser(null);
    callbacks?.onEnded();
    callbacks?.clearCache();
  };

  const synchronize = (allowStart = true) => {
    if (sessionSignal.aborted) return;
    if (ended) {
      end();
      return;
    }
    const current = snapshot(keycloak);
    if (!current) {
      if (accepted || keycloak.authenticated) end();
      else callbacks?.onUser(null);
      return;
    }
    if (accepted && accepted !== current.authority) {
      end();
      return;
    }
    if (!accepted) {
      if (!allowStart || !callbacks) return;
      accepted = current.authority;
      acceptedSessionID = current.sessionID;
      sessionSignal = setAccessTokenProvider(refresh, closeAccessToken);
    }
    if (!expired) callbacks?.onUser(current.user);
  };

  const requireActive = () => {
    if (ended || !accepted || sessionSignal.aborted)
      throw new DOMException("The session has ended.", "AbortError");
    return sessionSignal;
  };

  const requireCurrent = () => {
    requireActive();
    const current = snapshot(keycloak);
    if (!current || current.authority !== accepted) {
      end();
      throw new DOMException(
        "The authentication session changed.",
        "AbortError",
      );
    }
    return current;
  };

  const restrictExpiredSession = () => {
    if (expired || ended || sessionSignal.aborted) return;
    expired = true;
    // Abort protected requests and retain only the same session's close endpoint.
    if (callbacks)
      sessionSignal = setAccessTokenProvider(undefined, closeAccessToken);
    callbacks?.onExpired();
    callbacks?.onUser(null);
    callbacks?.clearCache();
  };

  const closeAccessToken = () => {
    const current = requireCurrent();
    return keycloak.isTokenExpired(1) ? undefined : current.accessToken;
  };

  const closeAndLogout = async (
    startLogout: () => Promise<void>,
    view: AbortSignal,
  ) => {
    view.throwIfAborted();
    const needsRenewal = !closeAccessToken();
    // Sign-out with an expired token hides protected data before it renews.
    if (needsRenewal) restrictExpiredSession();
    allowAutomaticRecovery = false;
    const controller = new AbortController();
    const timeout = setTimeout(() => {
      controller.abort(new DOMException("Sign-out timed out.", "TimeoutError"));
    }, signOutTimeoutMs);
    const signal = AbortSignal.any([controller.signal, view, sessionSignal]);
    let stopWaiting: (() => void) | undefined;
    try {
      if (needsRenewal) {
        // Keycloak queues its callers behind any refresh already in progress.
        // Bound this wait without clearing or reusing that request's authority.
        const timedOut = new Promise<never>((_, reject) => {
          stopWaiting = () =>
            reject(
              signal.reason instanceof Error ?
                signal.reason
              : new Error("Sign-out timed out."),
            );
          signal.addEventListener("abort", stopWaiting, { once: true });
        });
        await Promise.race([refresh(), timedOut]);
      }
      signal.throwIfAborted();
      const { response } = await closeStudyExportBrowserDownloadSession({
        signal,
        cache: "no-store",
        throwOnError: true,
      });
      signal.throwIfAborted();
      requireCurrent();
      if (response.status !== 204)
        throw new Error(
          "The server did not confirm cancellation of pending downloads.",
        );
    } catch (error) {
      signal.throwIfAborted();
      throw error;
    } finally {
      clearTimeout(timeout);
      if (stopWaiting) signal.removeEventListener("abort", stopWaiting);
    }

    try {
      // Keycloak needs the current token for its logout request.
      const pending = startLogout();
      end();
      await pending;
    } catch (error) {
      end();
      throw error;
    }
  };

  const renewAccessToken = async () => {
    requireCurrent();
    try {
      await keycloak.updateToken(30);
    } catch (error) {
      // Keycloak treats a token endpoint 400 as revocation and clears its
      // credentials asynchronously. Detach before that clear completes.
      if (
        error instanceof Error &&
        "response" in error &&
        error.response instanceof Response &&
        error.response.status === 400
      )
        end();
      else {
        requireCurrent();
        if (keycloak.isTokenExpired(1)) {
          allowAutomaticRecovery = false;
          restrictExpiredSession();
        }
      }
      throw error;
    }
    const current = requireCurrent();
    if (keycloak.isTokenExpired(1)) {
      restrictExpiredSession();
      return undefined;
    }
    if (expired && allowAutomaticRecovery) {
      expired = false;
      if (callbacks)
        sessionSignal = setAccessTokenProvider(refresh, closeAccessToken);
    }
    synchronize(false);
    return current.accessToken;
  };

  const refresh = async () => {
    requireCurrent();
    renewal ??= Promise.resolve()
      .then(renewAccessToken)
      .finally(() => {
        clearTimeout(renewalDeadline);
        renewalDeadline = undefined;
        renewal = undefined;
      });
    // Requests wait for the renewal. An expired token keeps the dashboard
    // visible only until the renewal fails or exceeds this bound.
    if (!expired && keycloak.isTokenExpired(1))
      renewalDeadline ??= setTimeout(() => {
        if (keycloak.isTokenExpired(1)) restrictExpiredSession();
      }, renewalTimeoutMs);
    return renewal;
  };

  /** Reopens an expired session on request, also after a failed renewal or sign-out. */
  const reconnect = async (view: AbortSignal) => {
    view.throwIfAborted();
    requireCurrent();
    allowAutomaticRecovery = true;
    let timeout: ReturnType<typeof setTimeout> | undefined;
    const timedOut = new Promise<never>((_, reject) => {
      timeout = setTimeout(
        () =>
          reject(new DOMException("Reconnecting timed out.", "TimeoutError")),
        renewalTimeoutMs,
      );
    });
    try {
      // A renewal that finishes after the bound still reopens the session.
      const token = await Promise.race([refresh(), timedOut]);
      // A wrong device clock lets a new token look expired.
      if (!token) throw new Error("The renewed session has already expired.");
    } finally {
      clearTimeout(timeout);
    }
  };

  const handlers = {
    onAuthSuccess: () => synchronize(),
    onAuthError: () => {
      if (accepted) end();
    },
    onAuthLogout: () => {
      if (accepted || ended) end();
    },
    onAuthRefreshSuccess: () => synchronize(false),
    onAuthRefreshError: () => {
      if (accepted || ended) synchronize(false);
    },
    onTokenExpired: () => {
      if (!accepted || ended || sessionSignal.aborted) return;
      synchronize(false);
      if (callbacks) void refresh().catch(() => undefined);
    },
  };
  Object.assign(keycloak, handlers);

  let view: AbortController | undefined;
  return (next: SessionCallbacks) => {
    sessionSignal.throwIfAborted();
    view?.abort();
    const currentView = new AbortController();
    view = currentView;
    callbacks = next;
    sessionSignal = setAccessTokenProvider(
      accepted && !expired ? refresh : undefined,
      accepted ? closeAccessToken : undefined,
    );
    next.clearCache();
    if (ended) next.onEnded();
    else if (accepted) {
      if (expired) next.onExpired();
      synchronize(false);
      if (expired ? allowAutomaticRecovery : keycloak.isTokenExpired(1))
        void refresh().catch(() => undefined);
    }
    return {
      synchronize: () => {
        if (!currentView.signal.aborted) synchronize();
      },
      end: () => {
        if (!currentView.signal.aborted) end();
      },
      closeAndLogout: (startLogout: () => Promise<void>) =>
        closeAndLogout(startLogout, currentView.signal),
      reconnect: () => reconnect(currentView.signal),
      dispose: () => {
        if (currentView.signal.aborted) return;
        currentView.abort();
        callbacks = undefined;
        if (!sessionSignal.aborted) {
          sessionSignal = setAccessTokenProvider(undefined);
          next.clearCache();
        }
      },
    };
  };
};

const lifetimes = new WeakMap<
  SessionKeycloak,
  ReturnType<typeof createLifetime>
>();

export const bindKeycloakSession = (
  keycloak: SessionKeycloak,
  callbacks: SessionCallbacks,
) => {
  let attach = lifetimes.get(keycloak);
  if (!attach) {
    attach = createLifetime(keycloak);
    lifetimes.set(keycloak, attach);
  }
  return attach(callbacks);
};
