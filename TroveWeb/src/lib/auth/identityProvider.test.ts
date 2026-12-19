// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { describe, expect, it, vi } from "vitest";
import {
  enforceIdentityProvider,
  identityProviderStep,
  signInAttemptKey,
  type AttemptStorage,
  type IdentityProviderKeycloak,
} from "./identityProvider";

const returnURL = "https://trove.example.test/studies";

const memoryStorage = (initial?: string) => {
  const values = new Map<string, string>(
    initial ? [[signInAttemptKey, initial]] : [],
  );
  const storage: AttemptStorage = {
    getItem: (key) => values.get(key) ?? null,
    setItem: (key, value) => {
      values.set(key, value);
    },
    removeItem: (key) => {
      values.delete(key);
    },
  };
  return { storage, values };
};

const blockedStorage: AttemptStorage = {
  getItem: () => {
    throw new DOMException("Blocked", "SecurityError");
  },
  setItem: () => {
    throw new DOMException("Blocked", "SecurityError");
  },
  removeItem: () => {
    throw new DOMException("Blocked", "SecurityError");
  },
};

const keycloakFixture = (
  tokenParsed?: IdentityProviderKeycloak["tokenParsed"],
) => {
  const login = vi.fn<IdentityProviderKeycloak["login"]>(() =>
    Promise.resolve(),
  );
  const logout = vi.fn<IdentityProviderKeycloak["logout"]>(() =>
    Promise.resolve(),
  );
  const keycloak: IdentityProviderKeycloak = {
    authenticated: tokenParsed !== undefined,
    tokenParsed,
    login,
    logout,
  };
  return { keycloak, login, logout };
};

describe("identityProviderStep", () => {
  it("continues without a configured identity provider", () => {
    for (const authenticated of [true, false])
      expect(
        identityProviderStep({
          expected: undefined,
          authenticated,
          claim: undefined,
          attempt: "signing-in",
        }),
      ).toBe("continue");
  });

  it("continues a session of the configured identity provider", () => {
    for (const attempt of [undefined, "signing-out", "signing-in"] as const)
      expect(
        identityProviderStep({
          expected: "institution",
          authenticated: true,
          claim: "institution",
          attempt,
        }),
      ).toBe("continue");
  });

  it("signs out a session with a missing or different claim once", () => {
    for (const claim of [undefined, "other", "", ["institution"]])
      expect(
        identityProviderStep({
          expected: "institution",
          authenticated: true,
          claim,
          attempt: undefined,
        }),
      ).toBe("sign-out");
  });

  it("refuses a session without the claim after an attempt", () => {
    for (const attempt of ["signing-out", "signing-in"] as const)
      expect(
        identityProviderStep({
          expected: "institution",
          authenticated: true,
          claim: undefined,
          attempt,
        }),
      ).toBe("refuse");
  });

  it("signs in only after its own sign-out", () => {
    const step = (attempt?: "signing-out" | "signing-in") =>
      identityProviderStep({
        expected: "institution",
        authenticated: false,
        claim: undefined,
        attempt,
      });
    expect(step("signing-out")).toBe("sign-in");
    expect(step("signing-in")).toBe("continue");
    expect(step()).toBe("continue");
  });
});

describe("enforceIdentityProvider", () => {
  it("leaves the session and the storage alone without a configured provider", async () => {
    const { keycloak, login, logout } = keycloakFixture({});
    const { storage, values } = memoryStorage("signing-out");
    await expect(
      enforceIdentityProvider(keycloak, undefined, storage, returnURL),
    ).resolves.toBe("continue");
    expect(values.get(signInAttemptKey)).toBe("signing-out");
    expect(login).not.toHaveBeenCalled();
    expect(logout).not.toHaveBeenCalled();
  });

  it("accepts a session of the provider and clears the attempt", async () => {
    const { keycloak, login, logout } = keycloakFixture({
      identity_provider: "institution",
    });
    const { storage, values } = memoryStorage("signing-in");
    await expect(
      enforceIdentityProvider(keycloak, "institution", storage, returnURL),
    ).resolves.toBe("continue");
    expect(values.has(signInAttemptKey)).toBe(false);
    expect(login).not.toHaveBeenCalled();
    expect(logout).not.toHaveBeenCalled();
  });

  it("signs out a password session and then signs in again once", async () => {
    const { storage, values } = memoryStorage();
    const session = keycloakFixture({});
    await expect(
      enforceIdentityProvider(
        session.keycloak,
        "institution",
        storage,
        returnURL,
      ),
    ).resolves.toBe("redirecting");
    expect(session.logout).toHaveBeenCalledExactlyOnceWith({
      redirectUri: returnURL,
      logoutMethod: "POST",
    });
    expect(values.get(signInAttemptKey)).toBe("signing-out");

    const signedOut = keycloakFixture();
    await expect(
      enforceIdentityProvider(
        signedOut.keycloak,
        "institution",
        storage,
        returnURL,
      ),
    ).resolves.toBe("redirecting");
    expect(signedOut.login).toHaveBeenCalledExactlyOnceWith();
    expect(values.get(signInAttemptKey)).toBe("signing-in");

    // The claim still differs after the sign-in: no further redirect.
    const other = keycloakFixture({ identity_provider: "other" });
    await expect(
      enforceIdentityProvider(
        other.keycloak,
        "institution",
        storage,
        returnURL,
      ),
    ).resolves.toBe("refused");
    expect(other.login).not.toHaveBeenCalled();
    expect(other.logout).not.toHaveBeenCalled();

    // A sign-in that did not complete does not start another one.
    const returned = keycloakFixture();
    await expect(
      enforceIdentityProvider(
        returned.keycloak,
        "institution",
        storage,
        returnURL,
      ),
    ).resolves.toBe("continue");
    expect(returned.login).not.toHaveBeenCalled();
  });

  it("shows the message instead of redirecting when the attempt cannot be recorded", async () => {
    const { keycloak, login, logout } = keycloakFixture({});
    await expect(
      enforceIdentityProvider(
        keycloak,
        "institution",
        blockedStorage,
        returnURL,
      ),
    ).resolves.toBe("refused");
    expect(login).not.toHaveBeenCalled();
    expect(logout).not.toHaveBeenCalled();
  });

  it("does not sign in again when the sign-in cannot be recorded", async () => {
    const values = new Map([[signInAttemptKey, "signing-out"]]);
    const storage: AttemptStorage = {
      getItem: (key) => values.get(key) ?? null,
      setItem: () => {
        throw new DOMException("Quota exceeded", "QuotaExceededError");
      },
      removeItem: (key) => {
        values.delete(key);
      },
    };
    const { keycloak, login, logout } = keycloakFixture();
    await expect(
      enforceIdentityProvider(keycloak, "institution", storage, returnURL),
    ).resolves.toBe("continue");
    expect(login).not.toHaveBeenCalled();
    expect(logout).not.toHaveBeenCalled();
    expect(values.get(signInAttemptKey)).toBe("signing-out");
  });

  it("treats an unknown record as an attempt", async () => {
    const { keycloak, logout } = keycloakFixture({});
    const { storage } = memoryStorage("unexpected");
    await expect(
      enforceIdentityProvider(keycloak, "institution", storage, returnURL),
    ).resolves.toBe("refused");
    expect(logout).not.toHaveBeenCalled();
  });
});
