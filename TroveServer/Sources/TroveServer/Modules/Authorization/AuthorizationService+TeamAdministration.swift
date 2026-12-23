//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation


/// Team administration confirmed inside a database transaction.
struct TeamAdministration: Sendable {
    /// The team as read in the transaction, locked for writers.
    let group: Group
    let actor: AuditEvent.Context
    let isPlatformAdministrator: Bool
}


/// Authority to administer one team, prepared before the database transaction from the request, the stored
/// membership and a live read of the account. Valid for `DelegationAuthority.freshness`. The transaction confirms it
/// with `authorizeTeamAdministration`.
struct TeamAdministrationAccess: Sendable {
    enum Basis: Sendable {
        /// An administrator of the team, with the live read of the account when the access was prepared.
        case team(GrantorAuthority)
        /// A platform administrator, who administers every team without a membership.
        case platform(PlatformAdministrationAccess)
        /// A member who is the principal investigator of a study of the team, for reading the team's members only.
        case principalInvestigator(GrantorAuthority)
    }

    let groupID: UUID
    let basis: Basis
    fileprivate let context: AuthContext
    fileprivate let preparedAt: Date
}


extension AuthorizationService {
    /// Whether the researcher holds the principal investigator grant of a study of the team.
    private static func leadsStudy(of group: UUID, _ actor: AuditActor, on database: any Database) async throws -> Bool {
        try await TeamAuthority.studyGrants(of: actor, group: group, study: nil, on: database).values
            .contains { $0.contains(.principalInvestigator) }
    }

    /// Prepares the administration of a team by one of its administrators or by a platform administrator.
    ///
    /// Requires an interactive, undelegated and unexpired token of the researcher realm. An administrator of the team
    /// needs the stored `admin` membership and an enabled account in a live read. Anyone else needs platform
    /// administration. Pass `platformOnly` for operations that only platform administrators perform. An unknown team
    /// is 404 for platform administrators and 403 for everyone else.
    ///
    /// With `principalInvestigators`, a member who is the principal investigator of a study of the team also
    /// qualifies; only reading the team's members passes it.
    func prepareTeamAdministration(
        groupID: UUID, platformOnly: Bool = false, principalInvestigators: Bool = false
    ) async throws -> TeamAdministrationAccess {
        let preparedAt = Date()
        let context = try AuthContext.checkIsResearcher()
        guard context.delegationID == nil, let expiry = context.tokenExpiresAt, expiry > preparedAt else {
            throw ServerError.forbidden
        }
        let actor = context.auditContext.actor
        let database = groupRepository.database
        if !platformOnly, let role = try await TeamAuthority.role(of: actor, in: groupID, on: database) {
            let leads = principalInvestigators && role != .admin ? try await Self.leadsStudy(of: groupID, actor, on: database) : false
            if role == .admin || leads {
                let authority = try await grantorAuthority.fetch(actor)
                try Task.checkCancellation()
                guard authority.isEnabledAccount(of: actor) else { throw ServerError.forbidden }
                let basis: TeamAdministrationAccess.Basis = role == .admin ? .team(authority) : .principalInvestigator(authority)
                return .init(groupID: groupID, basis: basis, context: context, preparedAt: preparedAt)
            }
        }
        let platform = try await preparePlatformAdministration(role: platformAdminRole, context: context)
        guard try await groupRepository.find(id: groupID) != nil else {
            throw ServerError.notFound(resource: "Team", identifier: groupID.uuidString)
        }
        return .init(groupID: groupID, basis: .platform(platform), context: context, preparedAt: preparedAt)
    }

    /// Locks the team row, or with `lock` false only reads it, and confirms the prepared access on the transaction.
    /// Must run first in the transaction, which it sets to read committed on PostgreSQL.
    ///
    /// A team administrator needs the `admin` membership read on the transaction after the lock, so a removal or
    /// demotion that committed first is seen. A platform administrator's prepared access must still be fresh.
    func authorizeTeamAdministration(
        _ access: TeamAdministrationAccess, on transaction: any Database, lock: Bool = true
    ) async throws -> TeamAdministration {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        try await TeamRows.useReadCommitted(on: transaction)
        let found = lock ? try await TeamRows.lock(access.groupID, on: transaction) : try await Group.find(access.groupID, on: transaction)
        guard let group = found else {
            throw ServerError.notFound(resource: "Team", identifier: access.groupID.uuidString)
        }
        let now = Date()
        let context = access.context
        guard (0...DelegationAuthority.freshness).contains(now.timeIntervalSince(access.preparedAt)),
              let expiry = context.tokenExpiresAt, expiry > now else {
            throw ServerError.forbidden
        }
        switch access.basis {
        case .platform(let platform):
            return .init(group: group, actor: try platform.currentActor(), isPlatformAdministrator: true)
        case .team(let authority):
            let actor = context.auditContext.actor
            guard authority.isEnabledAccount(of: actor),
                  try await TeamAuthority.role(of: actor, in: access.groupID, on: transaction) == .admin else {
                throw ServerError.forbidden
            }
            return .init(group: group, actor: context.auditContext, isPlatformAdministrator: false)
        case .principalInvestigator(let authority):
            // A principal investigator only reads the team's members, which needs no lock.
            let actor = context.auditContext.actor
            guard !lock, authority.isEnabledAccount(of: actor), try await Self.leadsStudy(of: access.groupID, actor, on: transaction) else {
                throw ServerError.forbidden
            }
            return .init(group: group, actor: context.auditContext, isPlatformAdministrator: false)
        }
    }
}
