// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import Testing
@testable import TroveServer
import VaporTesting


/// A value derived from a questionnaire response is captured without the value that gives the study access to the response,
/// as an export of selected measurements does.
struct StudyExportDerivedValueTests {
    enum Change: Sendable, CaseIterable {
        case parentRetracted, secondResponse, withdrawal
        /// The later version refers to a response that never arrived. Only the captured version counts.
        case ineligibleLaterVersion

        var refuses: Bool { self != .ineligibleLaterVersion }
    }

    private static let researcher = StudyExportOmissionCountTests.downloadResearcher

    private static func accept(
        _ event: ValidatedExchangeEvent, fixture: ClinicalEventStoreTests.Fixture, on app: Application
    ) async throws {
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            let targets = event.outputs.isEmpty ? [] : fixture.targets(for: event)
            _ = try await ClinicalEventStore(database: app.db).accept(
                event, sourceID: fixture.source.id, targets: targets, installation: fixture.installation
            )
        }
    }

    /// Seals and queues an export of the eligible values of one record.
    static func queueDerivedValue(of record: UUID, study: UUID, on app: Application) async throws -> UUID {
        try await app.db.transaction { database in
            let sql = try #require(database as? any SQLDatabase)
            let query = StudyDataQuery(database: database)
            let fence = try await query.fence(query.page(studyID: study), studyID: study)
            let outputs = fence.page.outputs.filter { $0.recordID == record }
            let output = try #require(outputs.first)
            let grants = fence.grants.filter { $0.nodeID == output.nodeID }
            let enrollment = try #require(fence.enrollments.first { $0.id == output.enrollmentID })
            let header = ExportMembership.Header(
                studyID: study, id: UUID(), projectionSeed: UUID(), capturedAt: Date(), versions: .current, scope: ExportScope.full
            )
            var writer = try await StudyExportCaptureStore(sql: sql).begin(header)
            try await writer.appendEvent(outputs, enrollment: enrollment, receiving: false) { _ in grants }
            try await writer.seal(request: UUID())
            try await StudyExportExecution(sql: sql).enqueue(header.id)
            try #require(try await StudyExportDispatch(sql: sql).enqueue(header.id, by: researcher))
            return header.id
        }
    }

    private static func record(_ identifier: String, on app: Application) async throws -> UUID {
        let sql = try #require(app.db as? any SQLDatabase)
        let row = try await sql.raw("SELECT id FROM clinical_source_records WHERE identifier_value = \(bind: identifier)").first()
        return try #require(row).decode(column: "id", as: UUID.self)
    }

    private static func apply(_ change: Change, fixture: ClinicalEventStoreTests.Fixture, on app: Application) async throws {
        switch change {
        case .parentRetracted:
            let parent = try ClinicalGraphStoreTests.event(source: fixture.source, sequence: 1, includesContext: true)
            let record = parent.outputs[0].sourceRecordIdentifier
            try await accept(ClinicalRetractionTests.retraction(source: fixture.source, record: record), fixture: fixture, on: app)
        case .secondResponse:
            try await accept(ClinicalGraphStoreTests.event(source: fixture.source, sequence: 3, includesContext: true), fixture: fixture, on: app)
        case .withdrawal:
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: fixture.enrollmentIDs[0])
            }
        case .ineligibleLaterVersion:
            var later = try ClinicalRecordStoreTests.event(
                source: fixture.source, sequence: 4, version: nil, writer: nil, record: "record-2", outputs: ["output-2"]
            )
            let absent = ValidatedExchangeEvent.Identifier(system: "urn:questionnaire-response", value: "never-received")
            later.derivations = [.init(outputFullURL: later.outputs[0].fullURL, target: .logical(absent))]
            try await accept(later, fixture: fixture, on: app)
        }
    }

    @Test(arguments: Change.allCases)
    func aChangeOfTheResponseStopsStatusAndDownload(change: Change) async throws {
        try await TestApp.withApp(
            token: .researcher(groups: FrozenStudyExportTests.groups), grantorAuthority: FrozenStudyExportTests.live
        ) { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            for sequence in [1, 2] {
                let event = try ClinicalGraphStoreTests.event(source: fixture.source, sequence: sequence, includesContext: sequence == 1)
                try await Self.accept(event, fixture: fixture, on: app)
            }
            let study = fixture.studyIDs[0]
            let id = try await Self.queueDerivedValue(of: Self.record("record-2", on: app), study: study, on: app)
            let service = app.grove[StudyService.self]
            let reads: [@Sendable () async throws -> Void] = [
                {
                    let manifest = try await AuthContext.$current.withValue(Self.researcher) {
                        try await service.studyExportManifest(studyID: study, id: id)
                    }
                    #expect(manifest.preparation == .queued)
                },
                { try await service.authorizeArchiveSegment(studyID: study, id: id, actor: Self.researcher) }
            ]
            for read in reads { try await read() }
            try await Self.apply(change, fixture: fixture, on: app)
            for read in reads {
                if change.refuses {
                    await #expect { try await read() } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }
                } else {
                    try await read()
                }
            }
        }
    }

    /// Study data leaves out the second value, which refers to a response that never arrived. The export holds only the first.
    @Test
    func anotherValueOfTheEventDoesNotStopStatusAndDownload() async throws {
        try await TestApp.withApp(
            token: .researcher(groups: FrozenStudyExportTests.groups), grantorAuthority: FrozenStudyExportTests.live
        ) { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            var event = try ClinicalRecordStoreTests.event(
                source: fixture.source, sequence: 1, version: nil, writer: nil, record: "record-1", outputs: ["output-1", "output-2"]
            )
            let absent = ValidatedExchangeEvent.Identifier(system: "urn:questionnaire-response", value: "never-received")
            event.derivations = [.init(outputFullURL: event.outputs[1].fullURL, target: .logical(absent))]
            try await Self.accept(event, fixture: fixture, on: app)
            let study = fixture.studyIDs[0]
            let id = try await Self.queueDerivedValue(of: Self.record("record-1", on: app), study: study, on: app)
            let service = app.grove[StudyService.self]
            _ = try await AuthContext.$current.withValue(Self.researcher) {
                try await service.studyExportManifest(studyID: study, id: id)
            }
            try await service.authorizeArchiveSegment(studyID: study, id: id, actor: Self.researcher)
        }
    }
}
