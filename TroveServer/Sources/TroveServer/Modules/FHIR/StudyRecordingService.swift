//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import OpenAPIRuntime


extension StudyService {
    /// Downloading a recording's original bytes is a download, so it needs the study's data-exporter or
    /// principal-investigator grant; data pages show its attachment without it.
    static let recordingGrants = AuthContext.StudyGrant.dataExport

    func recording(studyID: UUID, grantID: UUID, versions: StudyDataQuery.Versions) async throws -> StudyRecordingDownload {
        let actor = try AuthContext.checkIsResearcher()
        _ = try await authorizationService.checkResearcherHasStudyDataAccess(
            studyID, actor: actor, on: repository.database, among: Self.recordingGrants
        )
        guard !repository.database.inTransaction else { throw AuditError.disclosureInsideTransaction }
        let (candidate, attachment, media) = try await repository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            let query = StudyDataQuery(database: transaction)
            let candidate = try await query.recording(grantID: grantID, studyID: studyID, versions: versions)
            let fence = try await query.fence(candidate, studyID: studyID, versions: versions)
            let study = try await self.repository.lockStudy(id: studyID, on: transaction)
            try await self.authorizationService.checkResearcherHasStudyDataAccess(study, actor: actor, on: transaction, among: Self.recordingGrants)
            guard let grant = fence.grants.first(where: { $0.id == grantID }), let output = candidate.outputs.first else {
                throw ServerError.notFound("Study recording not found")
            }
            let event = try await StudyDataExportStore(database: transaction).retainedEvent(id: output.eventID)
            try await query.requireEveryRowSelected(
                event, output: output, grant: grant, studyID: studyID, otherwise: .notFound("Study recording not found")
            )
            guard let attachment = event.recordings.first(where: { $0.declaration.output.fullURL == output.fullURL }) else {
                throw ServerError.notFound("Study recording not found")
            }
            let media = try StudyRecordingMedia(event: event, outputFullURL: output.fullURL)
            try await self.requireDeviceUnitRelease(eventID: output.eventID, media: media, studyID: studyID, on: transaction)
            return (candidate, attachment, media)
        }
        // Do not hold participant/enrollment locks during object reads and complete byte verification.
        let file = try await recordingDownloads.prepare(attachment)
        try await repository.database.transaction { transaction in
            try await TeamRows.useReadCommitted(on: transaction)
            let fence = try await StudyDataQuery(database: transaction).fence(candidate, studyID: studyID, versions: versions)
            let study = try await self.repository.lockStudy(id: studyID, on: transaction)
            try await self.authorizationService.checkResearcherHasStudyDataAccess(study, actor: actor, on: transaction, among: Self.recordingGrants)
            guard fence.grants.contains(where: { $0.id == grantID }) else { throw ServerError.notFound("Study recording not found") }
            // A grant under a revision that withholds unit facts can be attributed while the file is prepared.
            guard let eventID = candidate.outputs.first?.eventID else { throw ServerError.notFound("Study recording not found") }
            try await self.requireDeviceUnitRelease(eventID: eventID, media: media, studyID: studyID, on: transaction)
            guard actor.tokenExpiresAt.map({ $0 > Date() }) ?? true else { throw ServerError.invalidToken }
            try Task.checkCancellation()
            try await AuditRepository.recordDisclosureIntent(.init(
                context: actor.auditContext,
                action: .studyRecordingDisclosure,
                scope: .study(studyID: studyID, groupID: study.$group.id),
                target: .init(id: grantID, version: versions == .current ? "current" : "history")
            ), on: transaction)
        }
        return .init(body: RecordingDownloadBody(file: file).body, media: media)
    }

    /// The same decision as the record's data page: every one of this study's grants for the event counts.
    private func requireDeviceUnitRelease(
        eventID: UUID, media: StudyRecordingMedia, studyID: UUID, on transaction: any Database
    ) async throws {
        let receiving = try await StudyDeviceUnitDisclosure.receivingEvents([eventID], studyID: studyID, on: transaction)
        guard receiving.contains(eventID)
            || StudyDeviceUnitDisclosure.releasesUnchanged(media.format, isClinicalAttachment: media.isClinicalAttachment) else {
            throw ServerError.forbidden("This study does not receive device unit identifiers, which this recording format can carry")
        }
    }
}
