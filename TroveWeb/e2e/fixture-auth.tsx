// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

// Replaces the Keycloak auth context for component fixtures. The fixture user has no
// group memberships, so administrator actions stay hidden. The name matches the replaced hook.
// eslint-disable-next-line @eslint-react/no-unnecessary-use-prefix
export const useAuth = () => ({
  isAuthenticated: true,
  isInitialized: true,
  user: null,
  login: () => Promise.resolve(),
  logout: () => Promise.resolve(),
});
