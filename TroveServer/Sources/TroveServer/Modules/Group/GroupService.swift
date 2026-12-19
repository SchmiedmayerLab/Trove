//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import Grove


final class GroupService: Module, @unchecked Sendable {
    @Dependency(GroupRepository.self) var repository
    @Dependency(AuthorizationService.self) var authorizationService

    /// The caller's groups with the caller's role in each.
    func listGroups() async throws -> [(group: Group, role: AuthContext.GroupRole)] {
        let context = try authorizationService.checkIsResearcher()
        let accessibleNames = Array(context.groupMemberships.keys)
        return try await repository.findByNames(accessibleNames).compactMap { group in
            context.groupMemberships[group.name].map { (group, $0) }
        }
    }

    func getGroup(id: UUID) async throws -> (group: Group, role: AuthContext.GroupRole) {
        let group = try await authorizationService.checkResearcherHasGroupAccess(id, role: .researcher)
        guard let role = try AuthContext.requireCurrent().groupMemberships[group.name] else { throw ServerError.forbidden }
        return (group, role)
    }

    /// Returns upstream team IDs whose requested names are held by another local row.
    @discardableResult
    func syncGroups(from keycloakGroups: [KeycloakGroup]) async throws -> [UUID] {
        var pending = keycloakGroups
        while !pending.isEmpty {
            var deferred: [KeycloakGroup] = []
            for group in pending where try await !repository.syncGroupIfNameAvailable(id: group.id, name: group.name) {
                deferred.append(group)
            }
            // Another team's successful rename may have freed a name in this pass.
            if deferred.count == pending.count {
                repository.database.logger.warning(
                    "Keycloak team names already belong to different local groups", metadata: ["count": "\(deferred.count)"]
                )
                return deferred.map(\.id)
            }
            pending = deferred
        }
        return []
    }
}
