//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation


extension AuthorizationService {
    func checkResearcherHasStudyDataAccess(
        _ id: UUID,
        actor: AuthContext,
        on database: any Database,
        among grants: Set<AuthContext.StudyGrant> = AuthContext.StudyGrant.dataInspection
    ) async throws -> Study {
        guard actor.isResearcher else { throw ServerError.forbidden }
        guard let study = try await Study.find(id, on: database) else {
            throw ServerError.notFound(resource: "Study", identifier: id.uuidString)
        }
        try await checkResearcherHasStudyDataAccess(study, actor: actor, on: database, among: grants)
        return study
    }

    /// Recheck the exact locked study snapshot on the disclosure transaction. Inspecting collected data requires the
    /// study's data-reader, data-exporter or principal-investigator grant; downloading a recording passes
    /// `AuthContext.StudyGrant.dataExport` and excusing a task `AuthContext.StudyGrant.studyEditing`. No team role implies
    /// any of them.
    func checkResearcherHasStudyDataAccess(
        _ study: Study,
        actor: AuthContext,
        on database: any Database,
        among grants: Set<AuthContext.StudyGrant> = AuthContext.StudyGrant.dataInspection
    ) async throws {
        guard actor.isResearcher,
              try await TeamAuthority.holdsStudyGrant(of: actor.auditContext.actor, among: grants, study: study, on: database) else {
            throw ServerError.forbidden
        }
    }
}
