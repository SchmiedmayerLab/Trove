// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncKit
import Fluent
import Foundation
import GroveFHIRContract
import PostgresNIO
import SQLKit
import Testing
import TroveAPIClient
@testable import TroveServer
import VaporTesting


/// An export must not take the connections of other work, and work that has to wait for its locks can be repeated.
@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil), .timeLimit(.minutes(5)))
struct ExportConnectionTests {
    private struct Pool {
        let sql: any SQLDatabase
        let limit: Int
        let timeouts: [String]
    }

    @Test
    func eachPoolKeepsItsLimitAndTimeouts() async throws {
        try await TestApp.withApp { app, _ in
            let service = app.grove[StudyService.self]
            let exports = service.exportDatabases
            let pools = try [
                Pool(sql: #require(app.db as? any SQLDatabase), limit: DatabaseConfiguration.ConnectionLimit.requests, timeouts: ["5s", "0", "0"]),
                Pool(
                    sql: #require(exports.preparation as? any SQLDatabase),
                    limit: DatabaseConfiguration.ConnectionLimit.exports,
                    timeouts: ["10min", "15min", "5min"]
                ),
                Pool(
                    sql: #require(exports.disclosure as? any SQLDatabase),
                    limit: DatabaseConfiguration.ConnectionLimit.exportDisclosures,
                    timeouts: ["5s", "15min", "5min"]
                ),
                Pool(sql: service.exportLeaseHeartbeat.sql, limit: DatabaseConfiguration.ConnectionLimit.exportLease, timeouts: ["2s", "0", "0"])
            ]
            let used = try await withThrowingTaskGroup(of: (limit: Int, sessions: Set<Int>).self) { group in
                for pool in pools {
                    group.addTask { (pool.limit, try await Self.sessions(filling: pool.sql, to: pool.limit)) }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(used.count == pools.count)
            for pool in used {
                #expect(pool.sessions.count == pool.limit)
            }
            #expect(used.reduce(into: Set<Int>()) { $0.formUnion($1.sessions) }.count == pools.reduce(0) { $0 + $1.limit })
            for pool in pools {
                for (setting, value) in zip(["lock_timeout", "statement_timeout", "idle_in_transaction_session_timeout"], pool.timeouts) {
                    let row = try #require(try await pool.sql.raw("SELECT current_setting(\(bind: setting)) AS value").first())
                    let current = try row.decode(column: "value", as: String.self)
                    #expect(current == value, "\(setting)")
                }
            }
        }
    }

    @Test
    func exportsStayReadableWhilePreparationUsesAllItsConnections() async throws {
        try await TestApp.withApp(grantorAuthority: FrozenStudyExportTests.live) { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await StudyDataFixture.accept(fixture, on: app)
            let study = fixture.studyIDs[0]
            let service = app.grove[StudyService.self]
            try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
                let id = try await service.createStudyExport(studyID: study, input: Self.request()).id.requireId()
                let gate = ExportGate()
                await gate.arm(DatabaseConfiguration.ConnectionLimit.exports)
                let preparation = service.exportDatabases.preparation
                let holders = try await gate.hold({
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        for _ in 0..<DatabaseConfiguration.ConnectionLimit.exports {
                            group.addTask {
                                try await gate.openingOnFailure { try await preparation.transaction { _ in await gate.pass() } }
                            }
                        }
                        try await group.waitForAll()
                    }
                }, while: {
                    let manifest = try await service.studyExportManifest(studyID: study, id: id)
                    #expect(manifest.status == .queued)
                    let refusal = await #expect(throws: (any Error).self) { try await service.executeStudyExport(studyID: study, id: id) }
                    #expect(refusal.flatMap(ServerError.busy)?.status == .serviceUnavailable)
                })
                try holders.get()
                #expect(try await service.executeStudyExport(studyID: study, id: id).status == .ready)
            }
        }
    }

    /// The hook runs after rendering checked the records, so a lock on their owners would still be held.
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
            let export = try await gate.hold({
                try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
                    let capture = try await service.createStudyExport(studyID: study, input: Self.request())
                    try await StudyService.$renderTransactionEnds.withValue({ await gate.pass() }) {
                        _ = try await service.executeStudyExport(studyID: study, id: capture.id.requireId())
                    }
                }
            }, while: {
                try await StudyDataFixture.accept(fixture, on: app, sequence: 51, recordID: "during-rendering")
                try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: fixture.enrollmentIDs[0])
                }
            })
            let refusal = #expect(throws: ServerError.self) { try export.get() }
            #expect(refusal?.status == .forbidden)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT id FROM study_export_files").all().isEmpty)
        }
    }

    @Test
    func startingAnExportOnlyClaimsIt() async throws {
        try await TestApp.withApp(grantorAuthority: FrozenStudyExportTests.live) { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await StudyDataFixture.accept(fixture, on: app)
            let study = fixture.studyIDs[0]
            let service = app.grove[StudyService.self]
            let id = try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
                try await service.createStudyExport(studyID: study, input: Self.request()).id.requireId()
            }
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: fixture.enrollmentIDs[0])
            }
            let refusal = await #expect(throws: ServerError.self) {
                try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
                    try await service.executeStudyExport(studyID: study, id: id)
                }
            }
            #expect(refusal?.status == .forbidden)
            // The check of the records ended the attempt that the start had claimed.
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT attempt_id FROM study_export_attempts").all().count == 1)
            #expect(try await sql.raw("SELECT id FROM study_export_files").all().isEmpty)
        }
    }

    /// While an export of a study is published, its status stays readable and a started download of another one continues.
    /// Requests that need the study row are refused without keeping the disclosure connections.
    @Test
    func publicationDoesNotHoldTheDisclosuresOfItsStudy() async throws {
        let gate = ExportGate()
        try await TestApp.withApp(grantorAuthority: gate.authority()) { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await StudyDataFixture.accept(fixture, on: app)
            let study = fixture.studyIDs[0]
            let service = app.grove[StudyService.self]
            let actor = FrozenTaskExportTests.exportActor()
            let (ready, size) = try await AuthContext.$current.withValue(actor) {
                let id = try await service.createStudyExport(studyID: study, input: Self.request()).id.requireId()
                let manifest = try await service.executeStudyExport(studyID: study, id: id, archiveSegmentSize: 512)
                return (id, try #require(manifest.byteCount))
            }
            let download = try await AuthContext.$current.withValue(actor) {
                try await service.openArchiveDownload(studyID: study, id: ready).body
            }
            var parts = download.makeAsyncIterator()
            var received = try await parts.next()?.count ?? 0
            #expect(received == 512)

            try await Self.duringPublication(gate, fixture: fixture, on: app) { published in
                let limit = DatabaseConfiguration.ConnectionLimit.exportDisclosures
                let refusals = await Self.manifestRefusals(limit, study: study, id: ready, actor: actor, from: service)
                #expect(refusals == Array(repeating: true, count: limit))
                let status = try await AuthContext.$current.withValue(actor) {
                    try await service.studyExportManifest(studyID: study, id: published)
                }
                #expect(status.preparation == .preparing)
                while let part = try await parts.next() {
                    received += part.count
                }
            }
            #expect(Int64(received) == Int64(size))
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
                let (id, bytes) = try await Self.stageEvent(journal, fixture: fixture)
                let transport = ReceiverClientTransport(application: app, token: token)

                try await Self.duringPublication(gate, fixture: fixture, on: app) { _ in
                    let outcomes = try await ClientDeliveryRecoveryTests.drainer(journal: journal, transport: transport).drain()
                    #expect(outcomes.map(\.deliveryID) == [id])
                    guard case .waiting = outcomes.first?.status else {
                        Issue.record("A refused event must wait for its next attempt")
                        return
                    }
                    #expect(try await journal.receipt(for: id) == nil)
                    let withdrawal = "\(apiBasePath)/participant/enrollments/\(fixture.enrollmentIDs[0])/withdraw"
                    try await app.test(.POST, withdrawal, beforeRequest: { $0.bearerAuth(token) }) {
                        #expect($0.status == .serviceUnavailable)
                    }
                    try await Self.expectMembersRefusedAsBusy(fixture: fixture, token: token, on: app)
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
                let stored = try events.map { try $0.decode(column: "raw_bytes", as: Data.self) }
                #expect(stored == [bytes])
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
                try await Self.duringPublication(gate, fixture: fixture, on: app) { _ in
                    await #expect(throws: RecordingTransferDrainer.Failure.rejected(statusCode: 503)) {
                        try await drainer.transfer(transfer.transferID)
                    }
                    let recorded = try await journal.recordingTransfer(for: transfer.transferID)
                    let pending = try #require(recorded)
                    #expect(pending.receipt == nil)
                }
                let receipt = try await drainer.transfer(transfer.transferID)
                try transfer.commitment.verify(receipt, sourceID: transfer.sourceID, transferID: transfer.transferID)
                try await RecordingTransferHTTPTests.expectRows(transfers: 1, attempts: 1, receipts: 1, on: app)
            }
        }
    }
}


extension ExportConnectionTests {
    /// Holds as many connections as the pool may open and requires that a further statement gets none.
    private static func sessions(filling sql: any SQLDatabase, to limit: Int) async throws -> Set<Int> {
        let database = try #require(sql as? any Database)
        let gate = ExportGate()
        await gate.arm(limit)
        let sessions = try await gate.hold({
            try await withThrowingTaskGroup(of: Int.self) { group in
                for _ in 0..<limit {
                    group.addTask {
                        try await gate.openingOnFailure {
                            try await database.transaction { transaction in
                                let sql = try #require(transaction as? any SQLDatabase)
                                let row = try #require(try await sql.raw("SELECT pg_backend_pid() AS pid").first())
                                await gate.pass()
                                return try row.decode(column: "pid", as: Int.self)
                            }
                        }
                    }
                }
                return try await group.reduce(into: Set<Int>()) { $0.insert($1) }
            }
        }, while: {
            await #expect(throws: ConnectionPoolTimeoutError.self) { try await sql.raw("SELECT 1").run() }
        })
        return try sessions.get()
    }

    /// Reads the manifest several times at once and returns for each read whether it was refused as busy.
    private static func manifestRefusals(
        _ count: Int, study: UUID, id: UUID, actor: AuthContext, from service: StudyService
    ) async -> [Bool] {
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<count {
                group.addTask {
                    do {
                        _ = try await AuthContext.$current.withValue(actor) { try await service.studyExportManifest(studyID: study, id: id) }
                        return false
                    } catch {
                        return ServerError.busy(for: error) != nil
                    }
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
    }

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

    private static func stageEvent(
        _ journal: EventDeliveryJournal, fixture: ClinicalEventStoreTests.Fixture
    ) async throws -> (id: UUID, bytes: Data) {
        let bytes = try LocalPointEventFixture.bytes(source: fixture.source, sequence: 1, recordID: "during-publication")
        let projection = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: "test-target-selection-only")
        let payload = EventDeliveryJournal.Payload(
            bytes: bytes,
            targets: fixture.targets(for: projection).map { .init(consentID: $0.consentID, outputFullURLs: $0.outputFullURLs) }
        )
        let checkpoint = try await journal.checkpoint(for: fixture.source.id)
        let staged = try await journal.stage(from: checkpoint, nextCursor: Data([2]), payloads: [payload])
        return (try #require(staged.first), bytes)
    }

    private static func expectMembersRefusedAsBusy(
        fixture: ClinicalEventStoreTests.Fixture, token: String?, on app: Application
    ) async throws {
        let bytes = try LocalPointEventFixture.bytes(source: fixture.source, sequence: 3, recordID: "batch-member")
        let submission = try ClinicalEventBatchTests.submission(bytes, fixture: fixture)
        try await app.test(.POST, "\(apiBasePath)/participant/sources/\(fixture.source.id)/events/batch", beforeRequest: {
            $0.bearerAuth(token)
            $0.sourceInstallation(fixture.installationID)
            try $0.encodeJSONBody(Components.Schemas.EventBatchSubmission(events: [submission]))
        }) {
            #expect($0.status == .ok)
            let results = try $0.content.decode([Components.Schemas.EventBatchResult].self)
            #expect(results.map(\.problemStatus) == [503])
        }
        let omission = CollectionOmissionTests.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
        let results = try await CollectionOmissionTests.submit([omission], fixture: fixture, on: app)
        #expect(results.map(\.status) == [503])
    }

    /// Runs the body while the publication of an export of the participant holds its locks, and requires that it then completes.
    private static func duringPublication(
        _ gate: ExportGate, fixture: ClinicalEventStoreTests.Fixture, on app: Application, _ body: (UUID) async throws -> Void
    ) async throws {
        let study = fixture.studyIDs[0]
        let service = app.grove[StudyService.self]
        let actor = FrozenTaskExportTests.exportActor()
        let id = try await AuthContext.$current.withValue(actor) {
            try await service.createStudyExport(studyID: study, input: request(subjects: [fixture.enrollmentIDs[0]])).id.requireId()
        }
        let export = try await gate.hold({
            try await AuthContext.$current.withValue(actor) {
                try await StudyService.$renderTransactionEnds.withValue({ await gate.arm() }) {
                    try await service.executeStudyExport(studyID: study, id: id)
                }
            }
        }, while: {
            // Work that does not need the locked rows continues, such as the search of the export worker.
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await StudyExportDispatch(sql: sql).next() == nil)
            try await body(id)
        })
        #expect(try export.get().status == .ready)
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
