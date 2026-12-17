//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { toast } from "@schmiedmayerlab/grove-design-system";
import {
  type ReactNode,
  createContext,
  use,
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { apiSessionSignal } from "../api/client";
import { identityProvider } from "../env";
import { queryClient } from "../queryClient";
import { enforceIdentityProvider, tabStorage } from "./identityProvider";
import { getKeycloak, initKeycloak } from "./keycloak";
import { bindKeycloakSession, type AuthUser } from "./keycloakSession";

export type { GroupRole } from "./groupMemberships";
export type { AuthUser } from "./keycloakSession";

interface AuthContextValue {
  isAuthenticated: boolean;
  isInitialized: boolean;
  user: AuthUser | null;
  login: () => Promise<void>;
  logout: () => Promise<void>;
}

const AuthContext = createContext<AuthContextValue | undefined>(undefined);

type AuthState =
  | { status: "loading" | "ended" | "expired" | "failed" | "identity-provider" }
  | { status: "ready"; user: AuthUser | null };

const signInURL = () =>
  `${window.location.origin}${import.meta.env.BASE_URL}sign-in`;

export const AuthProvider = ({ children }: { children: ReactNode }) => {
  const [state, setState] = useState<AuthState>({ status: "loading" });
  const [closeFailure, setCloseFailure] = useState<"failed" | "timeout">();
  const [closing, setClosing] = useState(false);
  const closePendingRef = useRef(false);
  const sessionRef = useRef<ReturnType<typeof bindKeycloakSession> | null>(
    null,
  );

  useEffect(() => {
    let mounted = true;
    let initialized = false;
    let ended = false;
    let expired = false;
    let user: AuthUser | null = null;
    const lifecycle = bindKeycloakSession(getKeycloak(), {
      clearCache: () => queryClient.clear(),
      onUser: (current) => {
        user = current;
        if (current) expired = false;
        if (mounted && initialized && !ended && !expired)
          setState({ status: "ready", user });
      },
      onExpired: () => {
        expired = true;
        if (mounted) setState({ status: "expired" });
      },
      onEnded: () => {
        ended = true;
        if (mounted) setState({ status: "ended" });
      },
    });
    sessionRef.current = lifecycle;
    const init = async () => {
      try {
        await initKeycloak();
        if (!mounted) return;
        // Keycloak's onAuthSuccess during init has already accepted the
        // session; the check withholds the ready state, so a session without
        // the identity provider never shows the dashboard, and a refused
        // session is detached from API requests.
        const access = await enforceIdentityProvider(
          getKeycloak(),
          identityProvider,
          tabStorage,
          window.location.href,
        );
        if (access === "redirecting") return;
        if (access === "refused") {
          lifecycle.dispose();
          setState({ status: "identity-provider" });
          return;
        }
        lifecycle.synchronize();
        initialized = true;
        if (!ended && !expired) setState({ status: "ready", user });
      } catch {
        if (!mounted) return;
        lifecycle.end();
        setState({ status: "failed" });
      }
    };
    void init();
    return () => {
      mounted = false;
      lifecycle.dispose();
      if (sessionRef.current === lifecycle) sessionRef.current = null;
    };
  }, []);

  const login = useCallback(async () => {
    await getKeycloak().login();
  }, []);

  const logout = useCallback(async () => {
    const lifecycle = sessionRef.current;
    if (!lifecycle || closePendingRef.current) return;
    closePendingRef.current = true;
    setClosing(true);
    setCloseFailure(undefined);
    const signal = apiSessionSignal();
    const attempt = { redirectStarted: false };
    try {
      await lifecycle.closeAndLogout(() => {
        attempt.redirectStarted = true;
        return getKeycloak().logout({
          redirectUri: signInURL(),
          logoutMethod: "POST",
        });
      });
    } catch (error) {
      if (sessionRef.current !== lifecycle) return;
      if (attempt.redirectStarted) setState({ status: "failed" });
      else {
        setCloseFailure(
          error instanceof DOMException && error.name === "TimeoutError" ?
            "timeout"
          : "failed",
        );
        if (!signal.aborted)
          toast.error(
            "Unable to close your session. Please try signing out again.",
          );
      }
    } finally {
      closePendingRef.current = false;
      // A rebound effect retains both the pending ref and the button state.
      setClosing(false);
    }
  }, []);

  // The dashboard never showed this session, so it started no downloads to close.
  const signOutWithoutProvider = useCallback(() => {
    getKeycloak()
      .logout({ redirectUri: signInURL(), logoutMethod: "POST" })
      .catch(() => {
        toast.error("Unable to sign out. Please try again.");
      });
  }, []);

  const user = state.status === "ready" ? state.user : null;
  const isInitialized = state.status === "ready";
  const isAuthenticated = user !== null;

  const value = useMemo(
    () => ({ isAuthenticated, isInitialized, user, login, logout }),
    [isAuthenticated, isInitialized, user, login, logout],
  );

  if (state.status === "expired") {
    return (
      <div className="flex-center size-full flex-col gap-4">
        <p>Your session expired.</p>
        {closeFailure && (
          <p role="alert">
            {closeFailure === "timeout" ?
              "Sign-out timed out. Retry sign-out or reload to reconnect."
            : "Unable to close your session. Please try again."}
          </p>
        )}
        <button type="button" onClick={logout} disabled={closing}>
          Retry sign out
        </button>
        {closeFailure === "timeout" && (
          <button type="button" onClick={() => window.location.reload()}>
            Reload to reconnect
          </button>
        )}
      </div>
    );
  }

  if (state.status === "identity-provider") {
    return (
      <div className="flex-center size-full flex-col gap-4">
        <p className="max-w-96 text-center text-balance">
          This session did not sign in through your institution. Sign out, then
          sign in again with your institution&apos;s account.
        </p>
        <button type="button" onClick={signOutWithoutProvider}>
          Sign out
        </button>
      </div>
    );
  }

  if (state.status === "failed" || state.status === "ended") {
    return (
      <div className="flex-center size-full flex-col gap-4">
        <p>
          {state.status === "failed" ?
            "Unable to connect to the authentication service."
          : "Your session ended or its permissions changed."}
        </p>
        <button
          type="button"
          onClick={() => window.location.replace(signInURL())}
        >
          Continue to sign in
        </button>
      </div>
    );
  }

  // Block rendering until Keycloak has initialized so that synchronous
  // checks like `keycloak.authenticated` in route guards are accurate.
  if (!isInitialized) return null;

  return <AuthContext value={value}>{children}</AuthContext>;
};

/**
 * Hook to access the Keycloak auth context.
 */
export const useAuth = (): AuthContextValue => {
  const context = use(AuthContext);
  if (!context) {
    throw new Error("useAuth must be used within an AuthProvider");
  }
  return context;
};
