// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import { afterEach, describe, expect, it, vi } from "vitest";

const settings = {
  VITE_API_BASE_PATH: "https://trove.example.test",
  VITE_KEYCLOAK_URL: "https://trove.example.test/auth",
  VITE_KEYCLOAK_REALM: "trove",
  VITE_KEYCLOAK_CLIENT_ID: "trove-web",
};

/** Loads the configuration module with the runtime settings of env.js. */
const load = async (runtime: Record<string, string>) => {
  vi.resetModules();
  vi.stubGlobal("window", { __ENV__: { ...settings, ...runtime } });
  return import("./env");
};

afterEach(() => {
  vi.unstubAllGlobals();
});

describe("VITE_KEYCLOAK_IDENTITY_PROVIDER", () => {
  it("names the identity provider when set", async () => {
    const { identityProvider } = await load({
      VITE_KEYCLOAK_IDENTITY_PROVIDER: "institution",
    });
    expect(identityProvider).toBe("institution");
  });

  it("is absent when missing or empty", async () => {
    expect((await load({})).identityProvider).toBeUndefined();
    expect(
      (await load({ VITE_KEYCLOAK_IDENTITY_PROVIDER: "" })).identityProvider,
    ).toBeUndefined();
  });

  it("rejects a value that is no identity provider alias", async () => {
    for (const value of [
      "Institution",
      "1institution",
      "institution provider",
      "institution_provider",
      "a".repeat(41),
    ])
      await expect(
        load({ VITE_KEYCLOAK_IDENTITY_PROVIDER: value }),
      ).rejects.toThrow();
  });
});
