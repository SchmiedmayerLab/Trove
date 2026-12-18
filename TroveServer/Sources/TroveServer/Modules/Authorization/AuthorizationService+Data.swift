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
    /// Requires one of `grants` on the study, held through an active membership in its team. No team role implies a
    /// grant. Returns the study.
    func checkResearcherHoldsStudyGrant(
        _ id: UUID, among grants: Set<AuthContext.StudyGrant>, actor: AuthContext, on database: any Database
    ) async throws -> Study {
        guard actor.isResearcher else { throw ServerError.forbidden }
        guard let study = try await Study.find(id, on: database) else {
            throw ServerError.notFound(resource: "Study", identifier: id.uuidString)
        }
        try await checkResearcherHoldsStudyGrant(study, among: grants, actor: actor, on: database)
        return study
    }

    /// Recheck the exact locked study snapshot on the transaction of the effect.
    func checkResearcherHoldsStudyGrant(
        _ study: Study, among grants: Set<AuthContext.StudyGrant>, actor: AuthContext, on database: any Database
    ) async throws {
        guard actor.isResearcher,
              try await TeamAuthority.holdsStudyGrant(of: actor.auditContext.actor, among: grants, study: study, on: database) else {
            throw ServerError.forbidden
        }
    }

    /// Inspecting collected data requires the study's data-reader, data-exporter or principal-investigator grant;
    /// downloading a recording passes `AuthContext.StudyGrant.dataExport`.
    func checkResearcherHasStudyDataAccess(
        _ id: UUID,
        actor: AuthContext,
        on database: any Database,
        among grants: Set<AuthContext.StudyGrant> = AuthContext.StudyGrant.dataInspection
    ) async throws -> Study {
        try await checkResearcherHoldsStudyGrant(id, among: grants, actor: actor, on: database)
    }

    /// Recheck data access on the exact locked study snapshot of the disclosure transaction.
    func checkResearcherHasStudyDataAccess(
        _ study: Study,
        actor: AuthContext,
        on database: any Database,
        among grants: Set<AuthContext.StudyGrant> = AuthContext.StudyGrant.dataInspection
    ) async throws {
        try await checkResearcherHoldsStudyGrant(study, among: grants, actor: actor, on: database)
    }
}
