//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation


/// Team memberships, managed by administrators of the team and platform administrators.
extension GroupService {
    /// A team keeps at least one administrator: another active administrator membership must remain, counted under the
    /// team row lock. The rule applies to every caller, also to platform administrators.
    private static func requireAnotherAdministrator(besides member: TeamMemberRecord, on transaction: any Database) async throws {
        guard try await TeamMembershipRepository.otherActiveAdministrators(in: member.groupID, besides: member.id, on: transaction) > 0 else {
            throw ServerError.conflict("A team keeps at least one administrator")
        }
    }

    /// Records the revocation of each invitation in the team's scope.
    private static func recordRevocations(
        of invitations: [UUID], in group: UUID, actor: AuditEvent.Context, on transaction: any Database
    ) async throws {
        for invitation in invitations {
            try await AuditRepository.recordMutation(
                .init(context: actor, action: .teamInvitationRevoked, scope: .group(groupID: group), target: .init(id: invitation)),
                on: transaction
            )
        }
    }

    /// Records the revoked invitations, the revoked study grants, each in its study's scope, and the removal.
    private static func recordRemoval(
        of member: TeamMemberRecord, invitations: [UUID], grants: [StudyAccessGrantRecord], actor: AuditEvent.Context, on transaction: any Database
    ) async throws {
        let group = member.groupID
        try await recordRevocations(of: invitations, in: group, actor: actor, on: transaction)
        for grant in grants {
            try await AuditRepository.recordMutation(
                .init(
                    context: actor,
                    action: .studyAccessRevoked,
                    scope: .study(studyID: grant.studyID, groupID: group),
                    target: .init(id: grant.id, version: grant.kind.rawValue)
                ),
                on: transaction
            )
        }
        try await AuditRepository.recordMutation(
            .init(context: actor, action: .teamMemberRemoved, scope: .group(groupID: group), target: .init(id: member.id)),
            on: transaction
        )
    }

    /// A page of the team's active memberships in the order they were added, for administrators of the team, principal
    /// investigators of its studies and platform administrators.
    func listMembers(groupID: UUID, after cursor: String?, limit: Int) async throws -> (members: [TeamMemberRecord], next: UUID?) {
        let access = try await authorizationService.prepareTeamAdministration(groupID: groupID, principalInvestigators: true)
        let after = try cursor.map { try $0.requireId() }
        guard (1...100).contains(limit) else { throw ServerError.badRequest("Invalid member page size") }
        let rows = try await repository.database.transaction { transaction in
            _ = try await self.authorizationService.authorizeTeamAdministration(access, on: transaction, lock: false)
            return try await TeamMembershipRepository.activePage(group: groupID, after: after, limit: limit, on: transaction)
        }
        let members = Array(rows.prefix(limit))
        return (members, rows.count > limit ? members.last?.id : nil)
    }

    /// Sets the role of an active membership; the member's next request uses it. Setting the current role changes
    /// nothing. A demotion from administrator revokes, in the same transaction, the team's pending invitations that the
    /// member created. The change applies only to the expected version of the membership.
    func setMemberRole(
        groupID: UUID, membershipID: UUID, role: AuthContext.GroupRole, expectedVersion: Int64
    ) async throws -> TeamMemberRecord {
        let access = try await authorizationService.prepareTeamAdministration(groupID: groupID)
        return try await repository.database.transaction { transaction in
            let administration = try await self.authorizationService.authorizeTeamAdministration(access, on: transaction)
            // The team lock keeps the membership unchanged. Invitation rows are locked before the membership row.
            guard let member = try await TeamMembershipRepository.find(membershipID, in: groupID, on: transaction) else {
                throw ServerError.notFound(resource: "Team member", identifier: membershipID.uuidString)
            }
            guard member.removedAt == nil else { throw ServerError.conflict("The membership was removed") }
            // The platform role grants no team role: a platform administrator changes the roles of others only.
            let caller = administration.actor.actor
            guard !administration.isPlatformAdministrator || !caller.issuer.utf8.elementsEqual(member.member.issuer.utf8)
                || !caller.subject.utf8.elementsEqual(member.member.subject.utf8) else {
                throw ServerError.forbidden
            }
            guard member.version == expectedVersion else { throw ServerError.preconditionFailed("The membership changed") }
            guard member.role != role else {
                return member
            }
            if member.role == .admin {
                try await Self.requireAnotherAdministrator(besides: member, on: transaction)
            }
            let invitations = member.role == .admin
                ? try await TeamMembershipRepository.revokeInvitations(
                    createdBy: member.member, in: groupID, by: caller, on: transaction
                )
                : []
            let updated = try await TeamMembershipRepository.setRole(role, of: member, on: transaction)
            try await Self.recordRevocations(of: invitations, in: groupID, actor: administration.actor, on: transaction)
            try await AuditRepository.recordMutation(
                .init(
                    context: administration.actor,
                    action: .teamMemberRoleChanged,
                    scope: .group(groupID: groupID),
                    target: .init(id: membershipID, version: role.rawValue)
                ),
                on: transaction
            )
            return updated
        }
    }

    /// Removes an active membership; the member's next request no longer has it. In the same transaction the
    /// membership's study grants, the team's pending invitations for the member's recorded identity and those that the
    /// member created are revoked.
    /// A retry returns the original removal.
    func removeMember(groupID: UUID, membershipID: UUID) async throws -> TeamMemberRecord {
        let access = try await authorizationService.prepareTeamAdministration(groupID: groupID)
        return try await repository.database.transaction { transaction in
            let administration = try await self.authorizationService.authorizeTeamAdministration(access, on: transaction)
            let actor = administration.actor
            // The member's identity never changes, so it is read before the invitation rows are locked.
            guard let found = try await TeamMembershipRepository.find(membershipID, in: groupID, on: transaction) else {
                throw ServerError.notFound(resource: "Team member", identifier: membershipID.uuidString)
            }
            guard found.removedAt == nil else {
                return found
            }
            let invited = try await TeamMembershipRepository.revokePendingInvitations(
                of: found.member, in: groupID, by: actor.actor, on: transaction
            )
            let created = try await TeamMembershipRepository.revokeInvitations(
                createdBy: found.member, in: groupID, by: actor.actor, on: transaction
            )
            // The first revocation already ended the invitations for the member, so the two lists do not overlap.
            let invitations = invited + created
            guard let member = try await TeamMembershipRepository.lock(membershipID, in: groupID, on: transaction), member.removedAt == nil else {
                throw ServerError.unexpectedError
            }
            if member.role == .admin {
                try await Self.requireAnotherAdministrator(besides: member, on: transaction)
            }
            let grants = try await StudyAccessRepository.revokeActive(membership: membershipID, by: actor.actor, on: transaction)
            let removed = try await TeamMembershipRepository.remove(member, by: actor.actor, on: transaction)
            try await Self.recordRemoval(of: member, invitations: invitations, grants: grants, actor: actor, on: transaction)
            return removed
        }
    }
}
