// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import type Keycloak from "keycloak-js";

/**
 * With an identity provider, the server grants researcher authority only to
 * tokens whose `identity_provider` claim names it. A browser that already holds
 * a Keycloak session without the provider enters the dashboard with such a
 * session, for example a dashboard session from before the provider was
 * configured, an account console session, or another client's sign-in through
 * the realm. The dashboard then signs that session out once and signs in again,
 * which the researcher clients' sign-in flow sends to the provider. The sign-out
 * ends the browser's Keycloak session for every client of the realm. Keycloak
 * refuses to replace a session of another user with `prompt=login`, so the
 * sign-out comes first.
 */

/** Records the sign-in again in this tab, so that it happens at most once. */
export const signInAttemptKey = "trove.identity-provider-sign-in";

export type SignInAttempt = "signing-out" | "signing-in";

export type IdentityProviderStep =
  /** Nothing to do: no provider, a session of the provider, or no session. */
  | "continue"
  /** Sign out the session that did not sign in through the provider. */
  | "sign-out"
  /** Sign in after that sign-out. */
  | "sign-in"
  /** The session still lacks the provider; ask the user to sign out. */
  | "refuse";

export const identityProviderStep = ({
  expected,
  authenticated,
  claim,
  attempt,
}: {
  expected: string | undefined;
  authenticated: boolean;
  claim: unknown;
  attempt: SignInAttempt | undefined;
}): IdentityProviderStep => {
  if (!expected) return "continue";
  if (authenticated) {
    if (claim === expected) return "continue";
    return attempt ? "refuse" : "sign-out";
  }
  return attempt === "signing-out" ? "sign-in" : "continue";
};

export type AttemptStorage = Pick<
  Storage,
  "getItem" | "setItem" | "removeItem"
>;

/** An unreadable or unknown record counts as an attempt that ended, so it never starts another redirect. */
const readAttempt = (storage: AttemptStorage): SignInAttempt | undefined => {
  try {
    const value = storage.getItem(signInAttemptKey);
    if (value === null) return undefined;
    return value === "signing-out" ? value : "signing-in";
  } catch {
    return "signing-in";
  }
};

const recordAttempt = (storage: AttemptStorage, attempt: SignInAttempt) => {
  try {
    storage.setItem(signInAttemptKey, attempt);
    return storage.getItem(signInAttemptKey) === attempt;
  } catch {
    return false;
  }
};

const clearAttempt = (storage: AttemptStorage) => {
  try {
    storage.removeItem(signInAttemptKey);
  } catch {
    // A remaining record only replaces a later redirect with the message.
  }
};

/** The tab's session storage; a blocked storage fails each call, which the callers handle. */
export const tabStorage: AttemptStorage = {
  getItem: (key) => window.sessionStorage.getItem(key),
  setItem: (key, value) => {
    window.sessionStorage.setItem(key, value);
  },
  removeItem: (key) => {
    window.sessionStorage.removeItem(key);
  },
};

export type IdentityProviderKeycloak = Pick<
  Keycloak,
  "authenticated" | "tokenParsed" | "login" | "logout"
>;

/**
 * Applies the step for the initialized Keycloak instance. Returns whether the
 * dashboard continues, leaves the page for Keycloak, or shows the message.
 * A redirect starts only after its record is stored.
 */
export const enforceIdentityProvider = async (
  keycloak: IdentityProviderKeycloak,
  expected: string | undefined,
  storage: AttemptStorage,
  returnURL: string,
): Promise<"continue" | "redirecting" | "refused"> => {
  const claim: unknown = keycloak.tokenParsed?.identity_provider;
  const { authenticated } = keycloak;
  const step = identityProviderStep({
    expected,
    authenticated,
    claim,
    attempt: expected ? readAttempt(storage) : undefined,
  });
  switch (step) {
    case "continue":
      if (expected && authenticated) clearAttempt(storage);
      return "continue";
    case "sign-out":
      if (!recordAttempt(storage, "signing-out")) return "refused";
      await keycloak.logout({ redirectUri: returnURL, logoutMethod: "POST" });
      return "redirecting";
    case "sign-in":
      if (!recordAttempt(storage, "signing-in")) return "continue";
      await keycloak.login();
      return "redirecting";
    case "refuse":
      return "refused";
  }
};
