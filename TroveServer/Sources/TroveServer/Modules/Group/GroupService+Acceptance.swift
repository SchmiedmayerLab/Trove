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


/// The acceptance of team invitations at sign-in.
extension GroupService {
    /// Direction embeddings, overrides and isolates and invisible spaces, which would let a name look like another.
    /// Joiners and direction marks that names in some scripts need stay allowed.
    private static let spoofingScalars: Set<Unicode.Scalar> = Set(
        (0x202A...0x202E).compactMap(Unicode.Scalar.init) + (0x2066...0x2069).compactMap(Unicode.Scalar.init)
            + [0x200B, 0xFEFF].compactMap(Unicode.Scalar.init)
    )

    /// Accepts the team's invitations that are still pending after the team row lock.
    private static func accept(
        _ ids: [UUID], in group: UUID, for context: AuthContext, on transaction: any Database
    ) async throws -> [AcceptedInvitation] {
        guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        let now = try await TeamRows.currentTime(on: sql)
        let actor = context.auditContext.actor
        let removedAt = try await TeamMembershipRepository.latestRemoval(of: actor, in: group, on: transaction)
        var locked: [TeamInvitationRecord] = []
        for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
            // An invitation counts only when another person created it and when it is newer than the caller's last
            // removal from the team, so neither oneself nor an invitation from before a removal grants a membership.
            if let invitation = try await TeamInvitationRepository.lock(id, in: group, on: transaction),
               invitation.state(at: now) == .pending, invitation.createdAt <= now,
               invitation.createdBy != actor, removedAt.map({ invitation.createdAt > $0 }) ?? true {
                locked.append(invitation)
            }
        }
        var accepted: [AcceptedInvitation] = []
        for invitation in locked.sorted(by: { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }) {
            var member = try await TeamMembershipRepository.lockActive(of: actor, in: group, on: transaction)
            if let current = member {
                if invitation.role > current.role {
                    member = try await TeamMembershipRepository.setRole(invitation.role, of: current, on: transaction)
                }
            } else {
                member = try await TeamMembershipRepository.insert(actor, role: invitation.role, in: group, at: now, on: transaction)
            }
            guard let member else { throw ServerError.unexpectedError }
            try await TeamInvitationRepository.accept(invitation, membership: member.id, by: actor, at: now, on: transaction)
            var audit = context.auditContext
            audit.initiator = invitation.createdBy
            try await AuditRepository.recordMutation(
                .init(
                    context: audit,
                    action: .teamInvitationAccepted,
                    scope: .group(groupID: group),
                    target: .init(id: invitation.id, version: member.role.rawValue)
                ),
                on: transaction
            )
            accepted.append(.init(invitationID: invitation.id, groupID: group, role: member.role))
        }
        return accepted
    }


    /// Records the caller as a person who signed in, and accepts the invitations pending for the caller's identity.
    /// A caller whose token carries no identity is neither recorded nor accepts anything.
    ///
    /// Requires an interactive, undelegated and unexpired token of the researcher realm. Each accepted invitation adds
    /// a membership bound to the caller's issuer and subject, or raises the role of the caller's active membership to
    /// the invited role; an acceptance never lowers a role. The team rows are locked in ID order, then the invitations,
    /// then the memberships. Each acceptance writes `team.invitation.accepted` with the inviter as initiator. Calling it
    /// again accepts nothing more.
    func acceptInvitations() async throws -> InvitationAcceptance {
        let context = try AuthContext.checkIsResearcher()
        guard context.delegationID == nil, let expiry = context.tokenExpiresAt, expiry > Date() else {
            throw ServerError.forbidden
        }
        let kind = invitationSettings.kind
        guard let identity = Self.identity(of: context, kind: kind) else {
            return .init(kind: kind, identity: nil, accepted: [])
        }
        let actor = context.auditContext.actor
        let database = repository.database
        let pending = try await TeamInvitationRepository.pendingForIdentity(identity, kind: kind, excludingCreator: actor, on: database)
        if !pending.isEmpty {
            // A membership is granted only to an account that exists and is enabled.
            let authority = try await authorizationService.grantorAuthority.fetch(actor)
            try Task.checkCancellation()
            guard authority.isEnabledAccount(of: actor) else { throw ServerError.forbidden }
        }
        return try await database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            var accepted: [AcceptedInvitation] = []
            for group in Set(pending.map(\.group)).sorted(by: { $0.uuidString < $1.uuidString }) {
                guard try await TeamRows.lock(group, on: transaction) != nil else {
                    continue
                }
                let invitations = pending.filter { $0.group == group }.map(\.id)
                accepted += try await Self.accept(invitations, in: group, for: context, on: transaction)
            }
            // Only a verified email address, and a name without control characters or direction overrides, are recorded.
            let email = context.person.emailVerified ? TeamInvitationSettings.normalized(context.email, kind: .email) : nil
            let name = context.person.displayName.flatMap { name in
                name.unicodeScalars.contains { $0.properties.generalCategory == .control || Self.spoofingScalars.contains($0) } ? nil : name
            }
            let person = ResearcherIdentityRepository.Person(displayName: name, identity: identity, email: email)
            try await ResearcherIdentityRepository.record(actor, as: person, kind: kind, on: transaction)
            return .init(kind: kind, identity: identity, accepted: accepted)
        }
    }
}
