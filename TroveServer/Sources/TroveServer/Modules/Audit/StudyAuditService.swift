//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation


extension StudyService {
    func auditPage(studyID: UUID, before: UUID?, limit: Int) async throws -> StudyAuditPage {
        let study = try await authorizationService.checkResearcherHasStudyAuditAccess(studyID)
        let actor = try AuthContext.checkIsResearcher()
        let event = AuditEvent(
            context: actor.auditContext,
            action: .studyAuditDisclosure,
            scope: .study(studyID: studyID, groupID: study.$group.id),
            target: .init(id: studyID)
        )
        guard !repository.database.inTransaction else { throw AuditError.disclosureInsideTransaction }
        // The grant is read again with the page and the disclosure record, so a revocation that committed first is seen.
        return try await repository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            try await self.authorizationService.requireStudyAuditAccess(study, of: actor.auditContext.actor, on: transaction)
            let page = try await AuditRepository.studyPage(
                studyID: studyID, groupID: study.$group.id, before: before, limit: limit, on: transaction
            )
            try await AuditRepository.recordDisclosureIntent(event, on: transaction)
            return page
        }
    }
}
