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


final class EnrollmentService: Module, @unchecked Sendable {
    @Dependency(EnrollmentRepository.self) var repository
    @Dependency(AuthorizationService.self) var authorizationService
    @Dependency(StudyRepository.self) var studyRepository

    /// The list names the study's participants, so it is collected data: the data grant is checked again on the
    /// study-locked transaction that reads the list and records its disclosure.
    func listEnrollments(studyId: UUID) async throws -> [Enrollment] {
        let actor = try AuthContext.checkIsResearcher()
        _ = try await authorizationService.checkResearcherHasStudyDataAccess(studyId, actor: actor, on: repository.database)
        guard !repository.database.inTransaction else { throw AuditError.disclosureInsideTransaction }
        return try await repository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            let study = try await self.studyRepository.lockStudy(id: studyId, on: transaction)
            try await self.authorizationService.checkResearcherHasStudyDataAccess(study, actor: actor, on: transaction)
            let enrollments = try await self.repository.listByStudyId(studyId, on: transaction)
            try await AuditRepository.recordDisclosureIntent(.init(
                context: actor.auditContext,
                action: .studyEnrollmentsDisclosure,
                scope: .study(studyID: studyId, groupID: study.$group.id),
                target: .init(id: studyId)
            ), on: transaction)
            return enrollments
        }
    }
}
