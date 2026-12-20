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
    let recovery: RecoveryMembershipMode

    @Dependency(GroupRepository.self) var repository
    @Dependency(AuthorizationService.self) var authorizationService
    @Dependency(TeamInvitationSettings.self) var invitationSettings
    @Dependency(DirectoryService.self) var directoryService

    init(recovery: RecoveryMembershipMode = .inactive) {
        self.recovery = recovery
    }

    /// The teams of the caller's active memberships with the caller's role in each. Empty for a researcher without one.
    func listGroups() async throws -> [(group: Group, role: AuthContext.GroupRole)] {
        let actor = try authorizationService.checkIsResearcher().auditContext.actor
        let roles = try await TeamAuthority.roles(of: actor, on: repository.database)
        if case .active = recovery, !roles.isEmpty {
            return try await groupEffect(read: Set(roles.keys.map(RecoveryScopeID.team))) { transaction in
                guard try await TeamAuthority.roles(of: actor, on: transaction) == roles else {
                    throw Self.recoveryUnavailable
                }
                let groups = try await Group.query(on: transaction).filter(\.$id ~~ Array(roles.keys)).sort(\.$name).all()
                return try groups.compactMap { group in
                    try roles[group.requireId()].map { (group, $0) }
                }
            }
        }
        return try await repository.find(ids: Array(roles.keys)).compactMap { group in
            try roles[group.requireId()].map { (group, $0) }
        }
    }

    func getGroup(id: UUID) async throws -> (group: Group, role: AuthContext.GroupRole) {
        let actor = try authorizationService.checkIsResearcher().auditContext.actor
        if case .active = recovery {
            return try await groupEffect(id) { transaction in
                guard let group = try await Group.find(id, on: transaction) else {
                    throw ServerError.notFound(resource: "Group", identifier: id.uuidString)
                }
                guard let role = try await TeamAuthority.role(of: actor, in: id, on: transaction) else { throw ServerError.forbidden }
                return (group, role)
            }
        }
        guard let group = try await repository.find(id: id) else {
            throw ServerError.notFound(resource: "Group", identifier: id.uuidString)
        }
        guard let role = try await TeamAuthority.role(of: actor, in: id, on: repository.database) else { throw ServerError.forbidden }
        return (group, role)
    }
}
