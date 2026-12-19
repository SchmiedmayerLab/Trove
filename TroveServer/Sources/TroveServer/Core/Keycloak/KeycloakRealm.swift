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

    /// The roles of a token or account of this realm that the server honors. The participant role counts only
    /// from the participant realm, and every other role only from the researcher realm. Dropping by string
    /// comparison also drops a canonically equivalent spelling of the participant role.
    func honoredRoles(_ roles: [String], participantRole: String) -> [String] {
        switch self {
        case .researcher: roles.filter { $0 != participantRole }
        case .participant: roles.filter { $0.utf8.elementsEqual(participantRole.utf8) }
        }
    }
}
