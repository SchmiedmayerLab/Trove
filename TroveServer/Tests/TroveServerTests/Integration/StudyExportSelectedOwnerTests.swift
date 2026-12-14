// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer


struct StudyExportSelectedOwnerTests {
    @Test
    func selectedEnrollmentWithoutMembersCannotFollowAReplacementParticipant() async throws {
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), grantorAuthority: FrozenStudyExportTests.live
        ) { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let study = try #require(fixture.studyIDs.first)
            let original = UUID()
            let replacement = UUID()
            let enrollmentID = UUID()
            for subject in [original, replacement] {
                try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: subject.uuidString, id: subject)
            }
            try await Enrollment(participantId: original, studyId: study, currentRevision: 1, id: enrollmentID).create(on: app.db)
            var scope = ExportScope.full
            scope.subjectIds = [enrollmentID.uuidString]
            let request = Components.Schemas.FrozenExportRequest(requestId: UUID().uuidString, versions: .current, scope: scope)
            let actor = StudyExportOmissionCountTests.downloadResearcher
            let service = app.grove[StudyService.self]
            let capture = try await AuthContext.$current.withValue(actor) {
                try await service.createStudyExport(studyID: study, input: request)
            }
            let exportID = try capture.id.requireId()
            #expect(capture.outputCount == 0)
            try await service.authorizeArchiveSegment(studyID: study, id: exportID, actor: actor)

            let sql = try #require(app.db as? any SQLDatabase)
            // Change the live participant while retaining the same enrollment ID in the same study.
            try await sql.raw("UPDATE enrollments SET participant_id = \(bind: replacement) WHERE id = \(bind: enrollmentID)").run()
            await #expect {
                try await AuthContext.$current.withValue(actor) {
                    try await service.studyExportManifest(studyID: study, id: exportID)
                }
            } throws: { ($0 as? ServerError)?.status == .forbidden }
            await #expect {
                try await service.authorizeArchiveSegment(studyID: study, id: exportID, actor: actor)
            } throws: { ($0 as? ServerError)?.status == .forbidden }
        }
    }
}
