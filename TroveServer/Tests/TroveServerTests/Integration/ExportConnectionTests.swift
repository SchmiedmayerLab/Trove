// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import GroveFHIRContract
import PostgresNIO
import SQLKit
import Testing
import TroveAPIClient
@testable import TroveServer
import VaporTesting


/// Holds one authority check. The next check after `arm` is the one that publication makes while it holds its locks.
private actor ExportGate {
    private var armed = false
    private let reached = AsyncStream<Void>.makeStream()
    private let opened = AsyncStream<Void>.makeStream()

    func arm() {
        armed = true
    }

    func pass() async {
        guard armed else {
            return
        }
        armed = false
        reached.continuation.finish()
        for await _ in opened.stream {}
    }

    func waitUntilReached() async {
        for await _ in reached.stream {}
    }

    func open() {
        opened.continuation.finish()
    }

    nonisolated func authority() -> GrantorAuthorityProvider {
        GrantorAuthorityProvider { actor in
            await self.pass()
            return try await FrozenStudyExportTests.live.fetch(actor)
        }
    }
}


/// An export must not take the connections of other work, and work that has to wait for its locks can be repeated.
@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil))
struct ExportConnectionTests {
    @Test
    func requestsShareTheLimitOfTheProcess() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let sessions = try await withThrowingTaskGroup(of: Int.self) { group in
                for _ in 0..<(2 * DatabaseConfiguration.ConnectionLimit.requests) {
                    group.addTask {
                        let row = try await sql.raw("SELECT pg_backend_pid() AS pid, pg_sleep(0.5)::text").first()
                        return try #require(row).decode(column: "pid", as: Int.self)
                    }
                }
                return try await group.reduce(into: Set<Int>()) { $0.insert($1) }
            }
            #expect(sessions.count == DatabaseConfiguration.ConnectionLimit.requests)
        }
    }

    /// One connection for requests shows that the export does not use it.
    @Test
    func renderingLeavesUploadsAndWithdrawalFreeAndPublicationChecksAgain() async throws {
        try await TestApp.withApp(grantorAuthority: FrozenStudyExportTests.live, postgresConnectionsPerEventLoop: 1) { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await StudyDataFixture.accept(fixture, on: app)
            let study = fixture.studyIDs[0]
            let service = app.grove[StudyService.self]
            let gate = ExportGate()
            await gate.arm()
            let export = Task {
                try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
                    let capture = try await service.createStudyExport(studyID: study, input: Self.request())
                    try await StudyService.$renderTransactionBegan.withValue({ await gate.pass() }) {
                        _ = try await service.executeStudyExport(studyID: study, id: capture.id.requireId())
                    }
                }
            }
            await gate.waitUntilReached()
            try await StudyDataFixture.accept(fixture, on: app, sequence: 51, recordID: "during-rendering")
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: fixture.enrollmentIDs[0])
            }
            await gate.open()
            let refusal = await #expect(throws: ServerError.self) { try await export.value }
            #expect(refusal?.status == .forbidden)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT id FROM study_export_files").all().isEmpty)
        }
    }

    @Test
    func eventsRefusedDuringPublicationAreDeliveredAfterwards() async throws {
        let gate = ExportGate()
        try await TestApp.withApp(
            token: .participant(subject: "test-participant"),
            validator: ClinicalEventBatchTests.validator(),
            grantorAuthority: gate.authority()
        ) { app, token in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await Self.withJournal { journal in
                try await SourceBindingFixture.registerJournal(journal, source: fixture.source, query: Data([1]), receiver: (app, token))
                let bytes = try LocalPointEventFixture.bytes(source: fixture.source, sequence: 1, recordID: "during-publication")
                let projection = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: "test-target-selection-only")
                let checkpoint = try await journal.checkpoint(for: fixture.source.id)
                let payload = EventDeliveryJournal.Payload(
                    bytes: bytes,
                    targets: fixture.targets(for: projection).map { .init(consentID: $0.consentID, outputFullURLs: $0.outputFullURLs) }
                )
                let staged = try await journal.stage(from: checkpoint, nextCursor: Data([2]), payloads: [payload])
                let id = try #require(staged.first)
                let transport = ReceiverClientTransport(application: app, token: token)

                try await Self.duringPublication(gate, fixture: fixture, on: app) {
                    let outcomes = try await ClientDeliveryRecoveryTests.drainer(journal: journal, transport: transport).drain()
                    #expect(outcomes.map(\.deliveryID) == [id])
                    guard case .waiting = outcomes.first?.status else {
                        Issue.record("A refused event must wait for its next attempt")
                        return
                    }
                    #expect(try await journal.receipt(for: id) == nil)
                    // A provider worker meets the same lock and repeats its page.
                    let refusal = await #expect(throws: PSQLError.self) {
                        try await StudyDataFixture.accept(fixture, on: app, sequence: 2, recordID: "from-provider")
                    }
                    #expect(refusal.map(ProviderAttemptFailure.classify) == .transient(notBefore: nil))
                }

                #expect(try await journal.pendingOmissionIDs().isEmpty)
                let later = Date().addingTimeInterval(600)
                let outcomes = try await ClientDeliveryRecoveryTests.drainer(journal: journal, transport: transport, now: later).drain()
                #expect(outcomes.map(\.status) == [.delivered])
                #expect(try await journal.receipt(for: id) != nil)
                let sql = try #require(app.db as? any SQLDatabase)
                let events = try await sql.raw("SELECT raw_bytes FROM clinical_events").all()
                #expect(try events.map { try $0.decode(column: "raw_bytes", as: Data.self) } == [bytes])
            }
        }
    }

    @Test
    func recordingRefusedDuringPublicationIsTransferredAfterwards() async throws {
        let gate = ExportGate()
        try await TestApp.withApp(
            token: .participant(subject: "test-participant"),
            storageProvider: InMemoryObjectStorageProvider(),
            grantorAuthority: gate.authority()
        ) { app, token in
            let fixture = try await RecordingTransferHTTPTests.prepare(on: app)
            try await Self.withJournal { journal in
                try await SourceBindingFixture.registerJournal(journal, source: fixture.source, query: Data([1]), receiver: (app, token))
                let transfer = try await ClientRecordingTransferTests.prepare(journal: journal, fixture: fixture)
                let drainer = try ClientRecordingTransferTests.drainer(
                    journal: journal, transport: ReceiverClientTransport(application: app, token: token)
                )
                try await Self.duringPublication(gate, fixture: fixture, on: app) {
                    await #expect(throws: RecordingTransferDrainer.Failure.rejected(statusCode: 503)) {
                        try await drainer.transfer(transfer.transferID)
                    }
                    #expect(try await journal.recordingTransfer(for: transfer.transferID)?.receipt == nil)
                }
                let receipt = try await drainer.transfer(transfer.transferID)
                try transfer.commitment.verify(receipt, sourceID: transfer.sourceID, transferID: transfer.transferID)
                try await RecordingTransferHTTPTests.expectRows(transfers: 1, attempts: 1, receipts: 1, on: app)
            }
        }
    }
}


extension ExportConnectionTests {
    // swiftlint:disable:next discouraged_optional_collection
    private static func request(subjects: [UUID]? = nil) -> Components.Schemas.FrozenExportRequest {
        .init(
            requestId: UUID().uuidString,
            versions: .current,
            scope: .init(
                tasksAndQuestionnaires: false, allMeasurements: true, clinicalDocuments: false, subjectIds: subjects?.map(\.uuidString)
            )
        )
    }

    /// Runs the body while the publication of an export of the participant holds its locks, and requires that it then completes.
    private static func duringPublication(
        _ gate: ExportGate, fixture: ClinicalEventStoreTests.Fixture, on app: Application, _ body: () async throws -> Void
    ) async throws {
        let study = fixture.studyIDs[0]
        let service = app.grove[StudyService.self]
        let actor = FrozenTaskExportTests.exportActor()
        let id = try await AuthContext.$current.withValue(actor) {
            try await service.createStudyExport(studyID: study, input: request(subjects: [fixture.enrollmentIDs[0]])).id.requireId()
        }
        await gate.arm()
        let export = Task {
            try await AuthContext.$current.withValue(actor) { try await service.executeStudyExport(studyID: study, id: id) }
        }
        await gate.waitUntilReached()
        // Work that does not need the locked rows continues, such as the search of the export worker.
        let sql = try #require(app.db as? any SQLDatabase)
        #expect(try await StudyExportDispatch(sql: sql).next() == nil)
        do {
            try await body()
        } catch {
            await gate.open()
            _ = try? await export.value
            throw error
        }
        await gate.open()
        #expect(try await export.value.status == .ready)
    }

    private static func withJournal(_ operation: (EventDeliveryJournal) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("trove-export-client-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let scope = try EventDeliveryJournal.Scope(
            backend: Servers.Server1.url().absoluteString, issuer: TestApp.issuer, subject: "test-participant"
        )
        try await ClientDeliveryRecoveryTests.withJournal(
            url: directory.appendingPathComponent("delivery.sqlite"), scope: scope, mode: .createNew, operation: operation
        )
    }
}
