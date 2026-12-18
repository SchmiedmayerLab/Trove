//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Grove


final class EnrollmentService: Module, @unchecked Sendable {
    @Dependency(EnrollmentRepository.self) var repository
    @Dependency(AuthorizationService.self) var authorizationService

    func listEnrollments(studyId: UUID) async throws -> [Enrollment] {
        let actor = try AuthContext.checkIsResearcher()
        // The list names the study's participants, so it is collected data.
        try await authorizationService.checkResearcherHasStudyDataAccess(studyId, actor: actor, on: repository.database)
        return try await repository.listByStudyId(studyId)
    }
}
