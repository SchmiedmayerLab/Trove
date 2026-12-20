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
    struct MembershipMutation: Sendable {
        let member: TeamMemberRecord
        var auditID: UUID?
        var invitations: [RecoveryMembershipEffect.InvitationRevocation] = []
        var grants: [RecoveryMembershipEffect.GrantRevocation] = []

        func restriction(_ action: RecoveryMembershipOperation.Action) throws -> RecoveryJournalResult.Outcome {
            guard let auditID else {
                return .unchanged
            }
            let effectiveAt = member.removedAt ?? member.updatedAt
            guard let version = UInt64(exactly: member.version) else { throw RecoveryGateError.invalid }
            return .restricted(.init(
                state: action == .remove ? .removed : .researcher,
                resultingVersion: version,
                effectiveAtMicroseconds: try GroupService.microseconds(effectiveAt),
                auditID: auditID,
                invitations: invitations,
                grants: grants
            ))
        }
    }

    static func microseconds(_ date: Date) throws -> Int64 {
        guard let time = Int64(exactly: (date.timeIntervalSince1970 * 1_000_000).rounded()) else {
            throw RecoveryGateError.invalid
        }
        return time
    }

    /// A team keeps at least one administrator, including when the caller administers the platform.
    static func requireAnotherAdministrator(besides member: TeamMemberRecord, on transaction: any Database) async throws {
        guard try await TeamMembershipRepository.otherActiveAdministrators(in: member.groupID, besides: member.id, on: transaction) > 0 else {
            throw ServerError.conflict("A team keeps at least one administrator")
        }
    }

    static func requireRoleChangeAuthority(_ member: TeamMemberRecord, administration: TeamAdministration) throws {
        let caller = administration.actor.actor
        guard !administration.isPlatformAdministrator || !caller.issuer.utf8.elementsEqual(member.member.issuer.utf8)
            || !caller.subject.utf8.elementsEqual(member.member.subject.utf8) else {
            throw ServerError.forbidden
        }
    }

    private static func recordRevocations(
        of invitations: [UUID], in group: UUID, actor: AuditEvent.Context, on transaction: any Database
    ) async throws -> [RecoveryMembershipEffect.InvitationRevocation] {
        var records: [RecoveryMembershipEffect.InvitationRevocation] = []
        for invitation in invitations {
            let receipt = try await AuditRepository.recordMutation(
                .init(context: actor, action: .teamInvitationRevoked, scope: .group(groupID: group), target: .init(id: invitation)),
                on: transaction
            )
            guard let revoked = try await TeamInvitationRepository.find(invitation, in: group, on: transaction),
                  let revokedAt = revoked.revokedAt else { throw RecoveryGateError.mismatch }
            records.append(.init(
                invitationID: invitation, effectiveAtMicroseconds: try microseconds(revokedAt), auditID: receipt.id
            ))
        }
        return records
    }

    static func changeRole(
        _ role: AuthContext.GroupRole,
        membershipID: UUID,
        expectedVersion: Int64,
        administration: TeamAdministration,
        on transaction: any Database
    ) async throws -> MembershipMutation {
        let groupID = try administration.group.requireId()
        guard let member = try await TeamMembershipRepository.find(membershipID, in: groupID, on: transaction) else {
            throw ServerError.notFound(resource: "Team member", identifier: membershipID.uuidString)
        }
        guard member.removedAt == nil else { throw ServerError.conflict("The membership was removed") }
        try requireRoleChangeAuthority(member, administration: administration)
        guard member.version == expectedVersion else { throw ServerError.preconditionFailed("The membership changed") }
        guard member.role != role else {
            return .init(member: member)
        }
        if member.role == .admin {
            try await requireAnotherAdministrator(besides: member, on: transaction)
        }
        // The team row protects incarnation/role discovery. Invitations precede membership locks.
        let invitations = member.role == .admin
            ? try await TeamMembershipRepository.revokeInvitations(
                createdBy: member.member, in: groupID, by: administration.actor.actor, on: transaction
            )
            : []
        guard let locked = try await TeamMembershipRepository.lock(membershipID, in: groupID, on: transaction),
              locked.version == member.version, locked.removedAt == nil else { throw RecoveryGateError.mismatch }
        let updated = try await TeamMembershipRepository.setRole(role, of: locked, on: transaction)
        let revoked = try await recordRevocations(of: invitations, in: groupID, actor: administration.actor, on: transaction)
        let receipt = try await AuditRepository.recordMutation(
            .init(
                context: administration.actor,
                action: .teamMemberRoleChanged,
                scope: .group(groupID: groupID),
                target: .init(id: membershipID, version: role.rawValue)
            ),
            on: transaction
        )
        return .init(member: updated, auditID: receipt.id, invitations: revoked)
    }

    static func remove(
        _ membershipID: UUID, administration: TeamAdministration, on transaction: any Database
    ) async throws -> MembershipMutation {
        let groupID = try administration.group.requireId()
        let actor = administration.actor
        guard let found = try await TeamMembershipRepository.find(membershipID, in: groupID, on: transaction) else {
            throw ServerError.notFound(resource: "Team member", identifier: membershipID.uuidString)
        }
        guard found.removedAt == nil else {
            return .init(member: found)
        }
        let invited = try await TeamMembershipRepository.revokePendingInvitations(of: found.member, in: groupID, by: actor.actor, on: transaction)
        let created = try await TeamMembershipRepository.revokeInvitations(createdBy: found.member, in: groupID, by: actor.actor, on: transaction)
        // The first revocation already ended invitations for the member, so the lists do not overlap.
        guard let member = try await TeamMembershipRepository.lock(membershipID, in: groupID, on: transaction),
              member.version == found.version, member.removedAt == nil else { throw RecoveryGateError.mismatch }
        if member.role == .admin {
            try await requireAnotherAdministrator(besides: member, on: transaction)
        }
        let grants = try await StudyAccessRepository.revokeActive(membership: membershipID, by: actor.actor, on: transaction)
        let removed = try await TeamMembershipRepository.remove(member, by: actor.actor, on: transaction)
        let invitations = try await recordRevocations(of: invited + created, in: groupID, actor: actor, on: transaction)
        var revoked: [RecoveryMembershipEffect.GrantRevocation] = []
        for grant in grants {
            let receipt = try await AuditRepository.recordMutation(
                .init(
                    context: actor,
                    action: .studyAccessRevoked,
                    scope: .study(studyID: grant.studyID, groupID: groupID),
                    target: .init(id: grant.id, version: grant.kind.rawValue)
                ),
                on: transaction
            )
            guard let revokedAt = grant.revokedAt,
                  let kind = RecoveryMembershipEffect.GrantRevocation.Kind(rawValue: grant.kind.rawValue) else {
                throw RecoveryGateError.mismatch
            }
            revoked.append(.init(
                studyID: grant.studyID, grantID: grant.id, kind: kind, effectiveAtMicroseconds: try microseconds(revokedAt), auditID: receipt.id
            ))
        }
        let receipt = try await AuditRepository.recordMutation(
            .init(context: actor, action: .teamMemberRemoved, scope: .group(groupID: groupID), target: .init(id: membershipID)),
            on: transaction
        )
        return .init(member: removed, auditID: receipt.id, invitations: invitations, grants: revoked)
    }
    /// A page of active memberships, for team administrators, principal investigators and platform administrators.
    func listMembers(groupID: UUID, after cursor: String?, limit: Int) async throws -> (members: [TeamMemberRecord], next: UUID?) {
        let access = try await authorizationService.prepareTeamAdministration(groupID: groupID, principalInvestigators: true)
        let after = try cursor.map { try $0.requireId() }
        guard (1...100).contains(limit) else { throw ServerError.badRequest("Invalid member page size") }
        let rows = try await groupEffect(groupID, study: access.rosterStudy) { transaction in
            _ = try await self.authorizationService.authorizeTeamAdministration(access, on: transaction, lock: false, isolationEstablished: true)
            return try await TeamMembershipRepository.activePage(group: groupID, after: after, limit: limit, on: transaction)
        }
        let members = Array(rows.prefix(limit))
        return (members, rows.count > limit ? members.last?.id : nil)
    }

    /// Sets the role of an active membership. Demotion revokes the pending invitations the member created.
    func setMemberRole(groupID: UUID, membershipID: UUID, role: AuthContext.GroupRole, expectedVersion: Int64) async throws -> TeamMemberRecord {
        let access = try await authorizationService.prepareTeamAdministration(groupID: groupID)
        if case .active(let runtime) = recovery, role == .researcher {
            return try await restrictMembership(
                .demoteAdministrator, membershipID: membershipID, expectedVersion: expectedVersion, access: access, runtime: runtime
            )
        }
        return try await groupEffect(groupID) { transaction in
            let administration = try await self.authorizationService.authorizeTeamAdministration(access, on: transaction, isolationEstablished: true)
            return try await Self.changeRole(
                role, membershipID: membershipID, expectedVersion: expectedVersion, administration: administration, on: transaction
            ).member
        }
    }

    /// Removes a membership and revokes its study grants and both sets of pending invitations.
    /// An authorized retry returns the original removal once its journal receipt is sealed.
    func removeMember(groupID: UUID, membershipID: UUID) async throws -> TeamMemberRecord {
        let access = try await authorizationService.prepareTeamAdministration(groupID: groupID)
        if case .active(let runtime) = recovery {
            return try await restrictMembership(.remove, membershipID: membershipID, expectedVersion: nil, access: access, runtime: runtime)
        }
        return try await groupEffect(groupID) { transaction in
            let administration = try await self.authorizationService.authorizeTeamAdministration(access, on: transaction, isolationEstablished: true)
            return try await Self.remove(membershipID, administration: administration, on: transaction).member
        }
    }
}
