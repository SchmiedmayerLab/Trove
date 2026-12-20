//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation


/// Authority to manage the grants of one study, prepared before the database transaction from the request, the stored
/// membership and grants, and a live read of the account. Valid for `DelegationAuthority.freshness`. The transaction
/// confirms it with `authorizeStudyAccess`.
struct StudyAccessAdministration: Sendable {
    let studyID: UUID
    let groupID: UUID
    fileprivate let context: AuthContext
    fileprivate let authority: GrantorAuthority
    fileprivate let preparedAt: Date

    var actor: AuditEvent.Context {
        context.auditContext
    }
}


extension AuthorizationService {
    /// Whether the researcher administers the study's team, or holds the study's principal investigator grant and
    /// `kind` is `data-reader`, `data-exporter`, `audit-reader`, `study-editor` or nil.
    private static func managesStudyAccess(
        _ actor: AuditActor, study: UUID, group: UUID, kind: AuthContext.StudyGrant?, on database: any Database
    ) async throws -> Bool {
        if try await TeamAuthority.role(of: actor, in: group, on: database) == .admin {
            return true
        }
        guard kind != .principalInvestigator else {
            return false
        }
        return try await TeamAuthority.studyGrants(of: actor, group: group, study: study, on: database)[study]?
            .contains(.principalInvestigator) == true
    }

    /// Prepares the management of a study's grants. An administrator of the study's team manages every grant; the
    /// study's principal investigator manages `data-reader`, `data-exporter`, `audit-reader` and `study-editor`. Requires an
    /// interactive, undelegated and unexpired token of the researcher realm and an enabled account in a live read. The
    /// platform administrator role grants nothing here. An unknown study is 404.
    func prepareStudyAccess(studyID: UUID) async throws -> StudyAccessAdministration {
        let preparedAt = Date()
        let context = try AuthContext.checkIsResearcher()
        guard context.delegationID == nil, let expiry = context.tokenExpiresAt, expiry > preparedAt else {
            throw ServerError.forbidden
        }
        guard let study = try await studyRepository.find(id: studyID) else {
            throw ServerError.notFound(resource: "Study", identifier: studyID.uuidString)
        }
        let actor = context.auditContext.actor
        guard try await Self.managesStudyAccess(actor, study: studyID, group: study.$group.id, kind: nil, on: studyRepository.database) else {
            throw ServerError.forbidden
        }
        let authority = try await grantorAuthority.fetch(actor)
        try Task.checkCancellation()
        guard authority.isEnabledAccount(of: actor) else { throw ServerError.forbidden }
        return .init(studyID: studyID, groupID: study.$group.id, context: context, authority: authority, preparedAt: preparedAt)
    }

    /// Locks the team row, or with `lock` false only reads it, and confirms the prepared access for grants of `kind`,
    /// or for reading the grants when `kind` is nil, on the transaction. Must run first in the transaction, which it
    /// sets to read committed on PostgreSQL.
    func authorizeStudyAccess(
        _ access: StudyAccessAdministration,
        kind: AuthContext.StudyGrant?,
        on transaction: any Database,
        lock: Bool = true,
        isolationEstablished: Bool = false
    ) async throws -> AuditEvent.Context {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        if isolationEstablished {
            try await TeamRows.requireReadCommittedRecheck(on: transaction)
        } else {
            try await TeamRows.useReadCommitted(on: transaction)
        }
        let group = lock ? try await TeamRows.lock(access.groupID, on: transaction) : try await Group.find(access.groupID, on: transaction)
        if lock {
            // After the team row and before memberships and grants, so that a deletion of the study waits or is seen.
            try await TeamRows.lockStudy(access.studyID, on: transaction)
        }
        guard group != nil, let study = try await Study.find(access.studyID, on: transaction), study.$group.id == access.groupID else {
            throw ServerError.notFound(resource: "Study", identifier: access.studyID.uuidString)
        }
        let now = Date()
        let context = access.context
        let actor = context.auditContext.actor
        guard (0...DelegationAuthority.freshness).contains(now.timeIntervalSince(access.preparedAt)),
              let expiry = context.tokenExpiresAt, expiry > now,
              access.authority.isEnabledAccount(of: actor),
              try await Self.managesStudyAccess(actor, study: access.studyID, group: access.groupID, kind: kind, on: transaction) else {
            throw ServerError.forbidden
        }
        return context.auditContext
    }
}
