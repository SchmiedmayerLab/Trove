//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import { z } from "zod";

declare global {
  interface Window {
    __ENV__?: {
      VITE_API_BASE_PATH?: string;
      VITE_KEYCLOAK_URL?: string;
      VITE_KEYCLOAK_REALM?: string;
      VITE_KEYCLOAK_CLIENT_ID?: string;
      VITE_DEVELOPMENT_PREVIEW?: string;
      VITE_KEYCLOAK_IDENTITY_PROVIDER?: string;
    };
  }
}

const envSchema = z.object({
  // Default env variables
  BASE_URL: z.string(),
  MODE: z.string(),
  DEV: z.boolean(),
  PROD: z.boolean(),
  SSR: z.boolean(),
  // Custom env variables
  VITE_API_BASE_PATH: z.url(),
  VITE_KEYCLOAK_URL: z.url(),
  VITE_KEYCLOAK_REALM: z.string().min(1),
  VITE_KEYCLOAK_CLIENT_ID: z.string().min(1),
  VITE_DEVELOPMENT_PREVIEW: z.enum(["true", "false"]).default("false"),
  // An alias as OpenTofu accepts it for the site's identity provider, or empty without one.
  VITE_KEYCLOAK_IDENTITY_PROVIDER: z
    .string()
    .regex(/^(?:[a-z][a-z0-9-]{0,39})?$/)
    .default(""),
});

export const env: ImportMetaEnv = envSchema.parse({
  ...import.meta.env,
  ...window.__ENV__,
});

/** Whether the deployment marks this instance as a development preview whose data may be reset. */
export const isDevelopmentPreview = env.VITE_DEVELOPMENT_PREVIEW === "true";

/** The identity provider whose sessions the dashboard accepts, when the deployment has one. */
export const identityProvider: string | undefined =
  String(env.VITE_KEYCLOAK_IDENTITY_PROVIDER) || undefined;
