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
import Logging
import SQLKit


final class StudyService: Module, @unchecked Sendable {
    @Dependency(StudyRepository.self) var repository
    @Dependency(AuthorizationService.self) var authorizationService
    @Dependency(RecordingDownloadService.self) var recordingDownloads
    @Dependency(ObjectStorageService.self) var exportStorage
    private let exportLeaseHeartbeat: StudyExportExecution
    let exportLimits: StudyExportLimits
    let authoringValidator: FHIRValidationClient
    let authoringExtractor: AuthoringExtractor

    init(
        authoringExtractor: AuthoringExtractor,
        authoringValidator: FHIRValidationClient,
        exportLeaseHeartbeat: StudyExportExecution,
        exportLimits: StudyExportLimits = .standard
    ) {
        self.authoringValidator = authoringValidator
        self.authoringExtractor = authoringExtractor
        self.exportLeaseHeartbeat = exportLeaseHeartbeat
        self.exportLimits = exportLimits
    }

    func renewExportLease(_ lease: StudyExportExecution.Lease) async throws -> Bool {
        try await exportLeaseHeartbeat.renew(lease)
    }

    func getStudy(id: UUID) async throws -> Study {
        try await readDraft(id: id) { study, _ in study }
    }

    func createStudy(groupId: UUID, study: Study) async throws -> Study {
        try await authorizationService.checkResearcherHasGroupAccess(groupId, role: .admin)
        let context = try AuthContext.checkIsResearcher().auditContext
        return try await repository.database.transaction { transaction in
            // Like other team writers, lock the team row first, so a concurrent removal or demotion is seen.
            try await TeamRows.useReadCommitted(on: transaction)
            guard try await TeamRows.lock(groupId, on: transaction) != nil else {
                throw ServerError.notFound(resource: "Group", identifier: groupId.uuidString)
            }
            try await self.authorizationService.requireTeamRole(.admin, in: groupId, of: context.actor, on: transaction)
            try await study.save(on: transaction)
            try await AuditRepository.recordMutation(AuditEvent(
                context: context,
                action: .studyDraftCreated,
                scope: .study(studyID: study.requireId(), groupID: groupId),
                target: .init(id: study.requireId(), version: study.draftRevision.uuidString)
            ), on: transaction)
            return study
        }
    }

    /// The group's studies with the caller's grants on each.
    func listStudies(groupId: UUID) async throws -> [(study: Study, grants: Set<AuthContext.StudyGrant>)] {
        try await authorizationService.checkResearcherHasGroupAccess(groupId, role: .researcher)
        let actor = try AuthContext.requireCurrent().auditContext.actor
        guard let sql = repository.database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        if try await RecoveryWithdrawal.inactive(on: sql) {
            let grants = try await TeamAuthority.studyGrants(of: actor, group: groupId, study: nil, on: repository.database)
            return try await repository.listAll(groupId: groupId).map { study in try (study, grants[study.requireId()] ?? []) }
        }
        return try await repository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            try await self.authorizationService.requireTeamRole(.researcher, in: groupId, of: actor, on: transaction)
            let studies = try await self.repository.listAll(groupId: groupId, on: transaction)
            var available: [(Study, Set<AuthContext.StudyGrant>)] = []
            for id in try studies.map({ try $0.requireID() }).sorted() {
                do {
                    let study = try await self.repository.studyForDisclosure(id: id, on: transaction)
                    guard study.$group.id == groupId else { throw RecoveryGateError.mismatch }
                    let grants = try await TeamAuthority.studyGrants(of: actor, study: study, on: transaction)
                    available.append((study, grants))
                } catch RecoveryGateError.pending {
                    continue
                }
            }
            return available
        }
    }

    func patchStudy(id: UUID, expectedRevision: UUID, patch: StudyPatch) async throws -> Study {
        try await editDraft(id: id, expectedRevision: expectedRevision) { study, _ in
            try study.apply(patch)
            return study
        }
    }

    func deleteStudy(id: UUID, expectedRevision: UUID) async throws {
        let authorized = try await authorizationService.checkResearcherHasStudyAccess(id, role: .admin)
        let actor = try AuthContext.checkIsResearcher()
        try await repository.database.transaction { transaction in
            // The team row, then the study row, in the order of the writers of members and study grants.
            try await TeamRows.useReadCommitted(on: transaction)
            guard try await TeamRows.lock(authorized.$group.id, on: transaction) != nil else {
                throw ServerError.notFound(resource: "Study", identifier: id.uuidString)
            }
            _ = try await self.repository.lockDraft(id: id, expectedRevision: expectedRevision, on: transaction)
            try await self.authorizationService.requireTeamRole(.admin, in: authorized.$group.id, of: actor.auditContext.actor, on: transaction)
            guard let study = try await self.repository.deleteUnusedDraft(
                id: id, expectedGroupID: authorized.$group.id, on: transaction
            ) else {
                throw ServerError.notFound(resource: "Study", identifier: id.uuidString)
            }
            let event = AuditEvent(
                context: actor.auditContext,
                action: .studyDraftDeleted,
                scope: .study(studyID: id, groupID: study.$group.id),
                target: .init(id: id)
            )
            try await AuditRepository.recordMutation(event, on: transaction)
        }
    }
}
