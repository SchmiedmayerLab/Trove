//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit


/// Team invitations, created and revoked by administrators of the team and platform administrators, and accepted by
/// the invited person at sign-in.
extension GroupService {
    /// An accepted invitation and the role in effect after it.
    struct AcceptedInvitation: Sendable {
        let invitationID: UUID
        let groupID: UUID
        let role: AuthContext.GroupRole
    }

    /// The caller's identity that invitations must name, and the invitations accepted by this call.
    struct InvitationAcceptance: Sendable {
        let kind: TeamInvitationSettings.Kind
        let identity: String?
        let accepted: [AcceptedInvitation]
    }

    /// Invitations default to 14 days and last at most 30 days.
    static let defaultInvitationLifetime: TimeInterval = 14 * 86_400
    static let maximumInvitationLifetime: TimeInterval = 30 * 86_400

    /// The caller's identity that invitations name, or nil when the token carries none: the configured account name
    /// claim, or a verified email address.
    static func identity(of context: AuthContext, kind: TeamInvitationSettings.Kind) -> String? {
        switch kind {
        case .account:
            context.person.accountName.flatMap { TeamInvitationSettings.normalized($0, kind: .account) }
        case .email:
            context.person.emailVerified ? TeamInvitationSettings.normalized(context.email, kind: .email) : nil
        }
    }

    /// Whether a person recorded with the identity holds an active membership in the team.
    private static func isActiveMember(
        _ identity: String, kind: TeamInvitationSettings.Kind, in group: UUID, on database: any Database
    ) async throws -> Bool {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let row = try await sql.raw("""
            SELECT 1 AS member FROM team_memberships m
            JOIN researcher_identities p ON p.issuer = m.member_issuer AND p.subject = m.member_subject
            WHERE m.group_id = \(bind: group) AND m.removed_at IS NULL AND p.identity_kind = \(bind: kind.rawValue)
                AND p.identity = \(bind: identity)
            LIMIT 1
            """)
            .first()
        return row != nil
    }

    /// The invited value as stored, under the deployment's identity kind and domain rule. A value with `@` needs an
    /// allowed domain, or, when the deployment allows none, the identity of a person who has signed in before.
    private func invitedIdentity(_ input: String, on database: any Database) async throws -> String {
        let settings = invitationSettings
        guard let identity = TeamInvitationSettings.normalized(input, kind: settings.kind) else {
            throw ServerError.badRequest(settings.kind == .email ? "Invite an email address in ASCII" : "Invite an account name in ASCII")
        }
        if let domain = TeamInvitationSettings.domain(of: identity) {
            let allowed = settings.allowedDomains.isEmpty
                ? try await ResearcherIdentityRepository.isKnown(identity, kind: settings.kind, on: database)
                : settings.allowedDomains.contains(domain)
            guard allowed else { throw ServerError.badRequest("The domain of the invited value is not allowed") }
        }
        return identity
    }

    /// A page of the team's invitations, newest first: pending ones, or all with `all`.
    func listInvitations(
        groupID: UUID, all: Bool, before cursor: String?, limit: Int
    ) async throws -> (invitations: [TeamInvitationRecord], next: UUID?) {
        let access = try await authorizationService.prepareTeamAdministration(groupID: groupID)
        let before = try cursor.map { try $0.requireId() }
        guard (1...100).contains(limit) else { throw ServerError.badRequest("Invalid invitation page size") }
        let rows = try await repository.database.transaction { transaction in
            _ = try await self.authorizationService.authorizeTeamAdministration(access, on: transaction, lock: false)
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let pendingAt = all ? nil : try await TeamRows.currentTime(on: sql)
            return try await TeamInvitationRepository.page(group: groupID, pendingAt: pendingAt, before: before, limit: limit, on: transaction)
        }
        let invitations = Array(rows.prefix(limit))
        return (invitations, rows.count > limit ? invitations.last?.id : nil)
    }

    /// Invites an identity to the team with a role. Refuses a second pending invitation for the identity in the team and
    /// an identity whose recorded person is an active member.
    func createInvitation(
        groupID: UUID, identity input: String, role: AuthContext.GroupRole, expiresAt requested: Date?
    ) async throws -> TeamInvitationRecord {
        let access = try await authorizationService.prepareTeamAdministration(groupID: groupID)
        let kind = invitationSettings.kind
        let identity = try await invitedIdentity(input, on: repository.database)
        // An invitation comes from another person; acceptance ignores one that the invited person created.
        guard try identity != Self.identity(of: AuthContext.requireCurrent(), kind: kind) else {
            throw ServerError.forbidden("Another administrator invites you")
        }
        return try await repository.database.transaction { transaction in
            let administration = try await self.authorizationService.authorizeTeamAdministration(access, on: transaction)
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            let now = try await TeamRows.currentTime(on: sql)
            let expiresAt = requested ?? now.addingTimeInterval(Self.defaultInvitationLifetime)
            guard expiresAt > now.addingTimeInterval(60) else { throw ServerError.badRequest("Invitations expire at least a minute ahead") }
            guard expiresAt <= now.addingTimeInterval(Self.maximumInvitationLifetime) else {
                throw ServerError.badRequest("Invitations expire within 30 days")
            }
            if let existing = try await TeamInvitationRepository.pending(identity, kind: kind, in: groupID, at: now, on: transaction) {
                throw ServerError.conflict("A pending invitation for this identity exists: \(existing.id.uuidString.lowercased())")
            }
            guard try await !Self.isActiveMember(identity, kind: kind, in: groupID, on: transaction) else {
                throw ServerError.conflict("The person is a member of the team")
            }
            let request = TeamInvitationRepository.Request(
                identity: identity, kind: kind, role: role, group: groupID, createdAt: now, expiresAt: expiresAt
            )
            let invitation = try await TeamInvitationRepository.insert(request, by: administration.actor.actor, on: transaction)
            try await AuditRepository.recordMutation(
                .init(
                    context: administration.actor,
                    action: .teamInvitationCreated,
                    scope: .group(groupID: groupID),
                    target: .init(id: invitation.id, version: role.rawValue)
                ),
                on: transaction
            )
            return invitation
        }
    }

    /// Revokes a pending invitation. A revoked or expired invitation is returned unchanged; an accepted invitation is 409.
    func revokeInvitation(groupID: UUID, invitationID: UUID) async throws -> TeamInvitationRecord {
        let access = try await authorizationService.prepareTeamAdministration(groupID: groupID)
        return try await repository.database.transaction { transaction in
            let administration = try await self.authorizationService.authorizeTeamAdministration(access, on: transaction)
            guard let invitation = try await TeamInvitationRepository.lock(invitationID, in: groupID, on: transaction) else {
                throw ServerError.notFound(resource: "Team invitation", identifier: invitationID.uuidString)
            }
            guard invitation.acceptedAt == nil else { throw ServerError.conflict("The invitation was accepted; remove the member instead") }
            // A retry returns the original revocation; an expired invitation stays expired. The expiry is compared with
            // the database clock, like the acceptance compares it.
            guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            guard invitation.revokedAt == nil, try await invitation.state(at: TeamRows.currentTime(on: sql)) == .pending else {
                return invitation
            }
            let revoked = try await TeamInvitationRepository.revoke(invitation, by: administration.actor.actor, on: transaction)
            try await AuditRepository.recordMutation(
                .init(
                    context: administration.actor,
                    action: .teamInvitationRevoked,
                    scope: .group(groupID: groupID),
                    target: .init(id: invitationID)
                ),
                on: transaction
            )
            return revoked
        }
    }

    /// Up to ten people who signed in before and match the query, for the invitation form of the team.
    func invitationCandidates(groupID: UUID, query input: String) async throws -> [ResearcherIdentityRepository.Person] {
        let access = try await authorizationService.prepareTeamAdministration(groupID: groupID)
        let query = input.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r")).lowercased()
        guard query.utf8.allSatisfy({ $0 < 0x80 }), (2...100).contains(query.utf8.count) else {
            throw ServerError.badRequest("Search with 2 to 100 ASCII characters")
        }
        return try await repository.database.transaction { transaction in
            _ = try await self.authorizationService.authorizeTeamAdministration(access, on: transaction, lock: false)
            return try await ResearcherIdentityRepository.candidates(matching: query, kind: self.invitationSettings.kind, on: transaction)
        }
    }
}
