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
import { queryClient } from "../queryClient";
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
  | { status: "loading" | "ended" | "expired" | "failed" }
  | { status: "ready"; user: AuthUser | null };

const failureMessage = {
  close: "Unable to close your session. Please try again.",
  reconnect:
    "Unable to renew your session. Check your connection and this device's clock, then try again.",
  timeout: "The request timed out. Try again or reload the page.",
};

const isTimeout = (error: unknown) =>
  error instanceof DOMException && error.name === "TimeoutError";

const signInURL = () =>
  `${window.location.origin}${import.meta.env.BASE_URL}sign-in`;

export const AuthProvider = ({ children }: { children: ReactNode }) => {
  const [state, setState] = useState<AuthState>({ status: "loading" });
  const [failure, setFailure] = useState<"close" | "reconnect" | "timeout">();
  const [pending, setPending] = useState(false);
  const pendingRef = useRef(false);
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
        if (current) {
          expired = false;
          setFailure(undefined);
        }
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
    if (!lifecycle || pendingRef.current) return;
    pendingRef.current = true;
    setPending(true);
    setFailure(undefined);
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
        setFailure(isTimeout(error) ? "timeout" : "close");
        if (!signal.aborted)
          toast.error(
            "Unable to close your session. Please try signing out again.",
          );
      }
    } finally {
      pendingRef.current = false;
      // A rebound effect retains both the pending ref and the button state.
      setPending(false);
    }
  }, []);

  const reconnect = useCallback(async () => {
    const lifecycle = sessionRef.current;
    if (!lifecycle || pendingRef.current) return;
    pendingRef.current = true;
    setPending(true);
    setFailure(undefined);
    try {
      await lifecycle.reconnect();
    } catch (error) {
      if (sessionRef.current === lifecycle)
        setFailure(isTimeout(error) ? "timeout" : "reconnect");
    } finally {
      pendingRef.current = false;
      setPending(false);
    }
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
        {failure && <p role="alert">{failureMessage[failure]}</p>}
        <button type="button" onClick={reconnect} disabled={pending}>
          Reconnect
        </button>
        <button type="button" onClick={logout} disabled={pending}>
          Retry sign out
        </button>
        {failure === "timeout" && (
          <button type="button" onClick={() => window.location.reload()}>
            Reload page
          </button>
        )}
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
