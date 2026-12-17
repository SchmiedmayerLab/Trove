//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//


/// The Keycloak realms whose tokens the server accepts. Each holds one population, so the
/// realm that issued a token decides which clients and roles the token may use.
enum KeycloakRealm: Sendable, CaseIterable {
    /// Researchers and platform administrators: the dashboard and the researcher tools.
    case researcher
    /// Participants: the participant app.
    case participant
}
