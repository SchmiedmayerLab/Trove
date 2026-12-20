//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation


/// Study grants, managed by administrators of the study's team and, for `data-reader`, `data-exporter`, `audit-reader`
/// and `study-editor`, by the study's principal investigator. Each grant and revocation is audited in the study's scope.
extension GroupService {
    private static func record(
        _ action: AuditEvent.Action, _ grant: StudyAccessGrantRecord, actor: AuditEvent.Context, on transaction: any Database
    ) async throws {
        try await AuditRepository.recordMutation(
            .init(
                context: actor,
                action: action,
                scope: .study(studyID: grant.studyID, groupID: grant.groupID),
                target: .init(id: grant.id, version: grant.kind.rawValue)
            ),
            on: transaction
        )
    }

    /// The study's active grants.
    func listStudyAccess(studyID: UUID) async throws -> [StudyAccessGrantRecord] {
        let access = try await authorizationService.prepareStudyAccess(studyID: studyID)
        return try await groupEffect(access.groupID, study: studyID) { transaction in
            _ = try await self.authorizationService.authorizeStudyAccess(access, kind: nil, on: transaction, lock: false, isolationEstablished: true)
            return try await StudyAccessRepository.active(study: studyID, on: transaction)
        }
    }

    /// Grants study access to an active member of the study's team; `created` is false when the member already holds
    /// it. Naming a principal investigator revokes the grant of the current one in the same transaction.
    func grantStudyAccess(
        studyID: UUID, membershipID: UUID, kind: AuthContext.StudyGrant
    ) async throws -> (grant: StudyAccessGrantRecord, created: Bool) {
        let access = try await authorizationService.prepareStudyAccess(studyID: studyID)
        return try await groupEffect(access.groupID, study: studyID, writingStudy: true) { transaction in
            let actor = try await self.authorizationService.authorizeStudyAccess(access, kind: kind, on: transaction, isolationEstablished: true)
            let group = access.groupID
            guard let member = try await TeamMembershipRepository.lock(membershipID, in: group, on: transaction) else {
                throw ServerError.notFound(resource: "Team member", identifier: membershipID.uuidString)
            }
            guard member.removedAt == nil else { throw ServerError.conflict("The membership was removed") }
            // One principal investigator per study: naming one locks the current holder to replace it.
            let holders = try await StudyAccessRepository.lockActive(
                study: studyID, kind: kind, membership: kind == .principalInvestigator ? nil : membershipID, on: transaction
            )
            if let existing = holders.first(where: { $0.membershipID == membershipID }) {
                return (existing, false)
            }
            if kind == .principalInvestigator {
                for previous in holders {
                    _ = try await StudyAccessRepository.revoke(previous, by: actor.actor, on: transaction)
                    try await Self.record(.studyAccessRevoked, previous, actor: actor, on: transaction)
                }
            }
            let grant = try await StudyAccessRepository.insert(kind, study: studyID, for: member, by: actor.actor, on: transaction)
            try await Self.record(.studyAccessGranted, grant, actor: actor, on: transaction)
            return (grant, true)
        }
    }

    /// Revokes a study grant. A retry returns the original revocation.
    func revokeStudyAccess(studyID: UUID, grantID: UUID) async throws -> StudyAccessGrantRecord {
        let access = try await authorizationService.prepareStudyAccess(studyID: studyID)
        // The kind of a grant never changes, so it is read before the transaction to choose the rule.
        guard let found = try await StudyAccessRepository.find(grantID, study: studyID, on: repository.database) else {
            throw ServerError.notFound(resource: "Study grant", identifier: grantID.uuidString)
        }
        return try await groupEffect(access.groupID, study: studyID, writingStudy: true) { transaction in
            let actor = try await self.authorizationService.authorizeStudyAccess(
                access, kind: found.kind, on: transaction, isolationEstablished: true
            )
            guard let grant = try await StudyAccessRepository.lock(grantID, study: studyID, on: transaction) else {
                throw ServerError.notFound(resource: "Study grant", identifier: grantID.uuidString)
            }
            guard grant.revokedAt == nil else {
                return grant
            }
            let revoked = try await StudyAccessRepository.revoke(grant, by: actor.actor, on: transaction)
            try await Self.record(.studyAccessRevoked, grant, actor: actor, on: transaction)
            return revoked
        }
    }
}
