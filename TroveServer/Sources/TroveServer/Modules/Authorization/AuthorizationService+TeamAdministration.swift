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
        case principalInvestigator(GrantorAuthority, study: UUID)
    }

    let groupID: UUID
    let basis: Basis
    var rosterStudy: UUID? {
        if case .principalInvestigator(_, let study) = basis {
            return study
        }
        return nil
    }

    fileprivate let context: AuthContext
    fileprivate let preparedAt: Date
}


extension AuthorizationService {
    /// Choose one qualifying study so the roster read can fence and recheck the same grant.
    private static func ledStudy(of group: UUID, _ actor: AuditActor, on database: any Database) async throws -> UUID? {
        let studies = try await TeamAuthority.studyGrants(of: actor, group: group, study: nil, on: database)
            .compactMap { $0.value.contains(.principalInvestigator) ? $0.key : nil }
            .sorted { $0.uuidString < $1.uuidString }
        for study in studies {
            do {
                try await RecoveryStudyGrantRestriction.requireAvailable(study, on: database)
                return study
            } catch RecoveryGateError.pending {
                continue
            } catch is RecoveryGateError {
                throw GroupService.recoveryUnavailable
            }
        }
        if !studies.isEmpty { throw GroupService.recoveryUnavailable }
        return nil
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
            let study = principalInvestigators && role != .admin ? try await Self.ledStudy(of: groupID, actor, on: database) : nil
            if role == .admin || study != nil {
                let authority = try await grantorAuthority.fetch(actor)
                try Task.checkCancellation()
                guard authority.isEnabledAccount(of: actor) else { throw ServerError.forbidden }
                let basis: TeamAdministrationAccess.Basis = study.map { .principalInvestigator(authority, study: $0) } ?? .team(authority)
                return .init(groupID: groupID, basis: basis, context: context, preparedAt: preparedAt)
            }
        }
        let platform = try await preparePlatformAdministration(role: platformAdminRole, context: context)
        guard try await groupRepository.find(id: groupID) != nil else {
            throw ServerError.notFound(resource: "Team", identifier: groupID.uuidString)
        }
        return .init(groupID: groupID, basis: .platform(platform), context: context, preparedAt: preparedAt)
    }

    /// Principal investigators can only read the roster. Lock the team and the exact qualifying study
    /// before checking freshness and grants, even though the caller requests read-only access.
    private func administrationGroup(_ access: TeamAdministrationAccess, lock: Bool, on transaction: any Database) async throws -> Group? {
        if let study = access.rosterStudy {
            guard !lock else { throw ServerError.forbidden }
            let group = try await TeamRows.lock(access.groupID, on: transaction)
            try await TeamRows.lockStudy(study, on: transaction)
            return group
        }
        return lock ? try await TeamRows.lock(access.groupID, on: transaction) : try await Group.find(access.groupID, on: transaction)
    }

    /// Confirms the prepared access on the transaction.
    /// Must run first in the transaction, which it sets to read committed on PostgreSQL.
    ///
    /// A team administrator needs the `admin` membership read on the transaction after the lock, so a removal or
    /// demotion that committed first is seen. A platform administrator's prepared access must still be fresh.
    func authorizeTeamAdministration(
        _ access: TeamAdministrationAccess, on transaction: any Database, lock: Bool = true, isolationEstablished: Bool = false
    ) async throws -> TeamAdministration {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        if isolationEstablished {
            try await TeamRows.requireReadCommittedRecheck(on: transaction)
        } else {
            try await TeamRows.useReadCommitted(on: transaction)
        }
        guard let group = try await administrationGroup(access, lock: lock, on: transaction) else {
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
        case let .principalInvestigator(authority, study):
            let actor = context.auditContext.actor
            guard authority.isEnabledAccount(of: actor),
                  try await Study.find(study, on: transaction)?.$group.id == access.groupID,
                  try await TeamAuthority.studyGrants(of: actor, group: access.groupID, study: study, on: transaction)[study]?
                    .contains(.principalInvestigator) == true else {
                throw ServerError.forbidden
            }
            return .init(group: group, actor: context.auditContext, isPlatformAdministrator: false)
        }
    }
}
