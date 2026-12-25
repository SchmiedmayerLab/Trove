// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import Logging
import SQLKit
import Synchronization
import Testing
import TroveAPITypes
@testable import TroveServer
import VaporTesting


/// Requests for a prepared export look for changes since its capture with a fixed number of statements.
struct StudyExportSealedReadTests {
    private typealias Fixture = TaskCompletionFixture

    enum TaskChange: Sendable, CaseIterable {
        case languageRevokedBeforeStart, laterConsent, consentBeforeStart, responseAltered, enrollmentEndAdded
    }

    private final class StatementCount: Sendable {
        let statements = Mutex<[String]>([])

        /// Counts the statements of `operation`, only those after the last insertion into `table` if given.
        func during(after table: String? = nil, _ operation: () async throws -> Void) async throws -> Int {
            statements.withLock { $0 = [] }
            try await operation()
            let statements = statements.withLock { $0 }
            guard let table else {
                return statements.count
            }
            return statements.count - 1 - (try #require(statements.lastIndex { $0.contains("INSERT INTO \(table)") }))
        }
    }

    private struct StatementLogHandler: LogHandler {
        let count: StatementCount
        var metadata: Logger.Metadata = [:]
        var logLevel: Logger.Level = .debug

        func log(event: LogEvent) {
            if event.message.description == "Executing query" { count.statements.withLock { $0.append("\(event.metadata?["sql"] ?? "")") } }
        }

        subscript(metadataKey key: String) -> Logger.Metadata.Value? {
            get { metadata[key] }
            set { metadata[key] = newValue }
        }
    }

    private static func administrator() async throws -> String {
        try await Fixture.token(subject: "researcher-test-user", roles: [TestApp.researcherRole], groups: ["/Test Group/admin"])
    }

    private static func withCountedApp(_ test: @escaping @Sendable (Application, String, StatementCount) async throws -> Void) async throws {
        let count = StatementCount()
        try await TestApp.withApp(
            token: .researcher(groups: FrozenStudyExportTests.groups),
            validator: QuestionnaireWorkerReply.validator(),
            grantorAuthority: PublicationWorkflowFixtures.authority,
            logger: Logger(label: "statements") { _ in StatementLogHandler(count: count) }
        ) { app, _ in
            try await test(app, FrozenTaskExportTests.exporter(), count)
        }
    }

    /// Prepares an export and counts the statements of its publication, manifest, index page, download and repeated creation.
    /// Publication takes its locks after it has inserted the index, so its count starts there.
    private static func statements(
        study: UUID, app: Application, bearer: String, count: StatementCount
    ) async throws -> [Int] {
        let request = UUID()
        let path = try await FrozenTaskExportTests.create(study, app: app, bearer: bearer, request: request)
        let id = try #require(UUID(uuidString: String(path.suffix(36))))
        var reads = [
            try await count.during(after: "study_export_file_members") {
                let manifest = try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
                    try await app.grove[StudyService.self].executeStudyExport(studyID: study, id: id)
                }
                try #require(manifest.status == .ready)
            }
        ]
        for part in ["", "/records?limit=1", "/download"] {
            reads.append(try await count.during {
                let response = try await app.sendRequest(.GET, path + part) { $0.bearerAuth(bearer) }
                try #require(response.status == .ok)
            })
        }
        reads.append(try await count.during {
            _ = try await FrozenTaskExportTests.create(study, app: app, bearer: bearer, request: request)
        })
        try #require(reads.allSatisfy { $0 > 0 })
        return reads
    }

    private static func apply(
        _ change: TaskChange, session: Components.Schemas.TaskSession, assignment: Fixture.Assignment, on app: Application
    ) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let enrollment = try assignment.task.enrollmentId.requireId()
        switch change {
        case .languageRevokedBeforeStart:
            try await sql.raw("""
                UPDATE questionnaire_language_approvals
                SET revoked_at = \(bind: session.startedAt.addingTimeInterval(-0.001)), revoked_by_issuer = 'https://issuer.example.test', revoked_by_subject = 'researcher'
                """)
                .run()
        case .laterConsent, .consentBeforeStart:
            let researcher = try await Self.administrator()
            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await ClinicalEventStoreTests.acceptConsent(enrollmentID: enrollment, on: app, revision: assignment.task.revision + 1)
            }
            if change == .consentBeforeStart {
                let time = session.startedAt.addingTimeInterval(-0.05)
                try await TaskHistoryFixture.backdateLatestConsent(of: enrollment, to: time, on: app.db)
            }
        case .responseAltered:
            try await sql.raw("UPDATE stored_artifacts SET byte_count = 0 WHERE owner_id = \(bind: enrollment) AND purpose = 'taskResponse'").run()
        case .enrollmentEndAdded:
            let end = session.startedAt.addingTimeInterval(86_400)
            try await sql.raw("UPDATE enrollments SET ends_at = \(bind: end) WHERE id = \(bind: enrollment)").run()
        }
    }

    @Test
    func statementsDoNotGrowWithTheRecordsOfAnExport() async throws {
        try await Self.withCountedApp { app, bearer, count in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let study = fixture.studyIDs[0]
            for sequence in 1...3 {
                try await StudyDataFixture.accept(fixture, on: app, sequence: UInt64(sequence), recordID: "record-\(sequence)")
            }
            let small = try await Self.statements(study: study, app: app, bearer: bearer, count: count)
            for sequence in 4...70 {
                try await StudyDataFixture.accept(fixture, on: app, sequence: UInt64(sequence), recordID: "record-\(sequence)")
            }
            let large = try await Self.statements(study: study, app: app, bearer: bearer, count: count)
            #expect(large == small)
        }
    }

    /// Members are inserted in groups of 64, and the second export fills its last group exactly.
    @Test
    func creationNeitherReadsNorInsertsEachRecordOnItsOwn() async throws {
        try await Self.withCountedApp { app, bearer, count in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            var created: [Int] = []
            var accepted = 0
            for total in [3, StudyExportCaptureStore.membersPerInsert, 70] {
                for sequence in (accepted + 1)...total {
                    try await StudyDataFixture.accept(fixture, on: app, sequence: UInt64(sequence), recordID: "record-\(sequence)")
                }
                accepted = total
                let request = UUID()
                created.append(try await count.during {
                    _ = try await FrozenTaskExportTests.create(fixture.studyIDs[0], app: app, bearer: bearer, request: request)
                })
                let path = try await FrozenTaskExportTests.create(fixture.studyIDs[0], app: app, bearer: bearer, request: request)
                #expect(try await FrozenTaskExportTests.execute(path, app: app, bearer: bearer).members.count == total)
            }
            try #require(created.allSatisfy { $0 > 0 })
            #expect(created[1] - created[0] < 61)
            #expect(created[2] - created[0] < 67)
        }
    }

    @Test
    func statementsDoNotGrowWithTheTasksOfAnExport() async throws {
        try await Self.withCountedApp { app, bearer, count in
            let researcher = try await Self.administrator()
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let session = try await Fixture.start(assignment.task, on: app)
                _ = try await Fixture.complete(assignment.task.id, session: session, bytes: Fixture.response(for: session), on: app)
            }
            let small = try await Self.statements(study: assignment.study, app: app, bearer: bearer, count: count)
            // Fewer than one page of checked tasks, with several completed ones.
            try await FrozenTaskExportPrefetchTests.addOpenOccurrences(copying: assignment.task, count: 70, on: app)
            let completed = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let page = try await app.grove[ConsentService.self].taskPage(
                    enrollmentID: assignment.task.enrollmentId.requireId(), cursor: nil, limit: 100
                )
                let now = Date()
                let open = page.items.filter { $0.state == .assigned && $0.opensAt <= now && ($0.cutoffAt ?? .distantFuture) > now }.prefix(5)
                for (index, task) in open.enumerated() {
                    let session = try await Fixture.start(task, on: app)
                    let bytes = try Fixture.response(for: session, identifier: "response-\(index)")
                    _ = try await Fixture.complete(task.id, session: session, bytes: bytes, on: app)
                }
                return open.count
            }
            try #require(completed == 5)
            let large = try await Self.statements(study: assignment.study, app: app, bearer: bearer, count: count)
            #expect(large == small)
        }
    }

    @Test(arguments: TaskChange.allCases)
    func aChangeThatRefusesACompletedTaskStopsTheNextRequest(change: TaskChange) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            // Leaves room between the consent and the start of the task.
            try await _Concurrency.Task.sleep(for: .milliseconds(100))
            let session = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let session = try await Fixture.start(assignment.task, on: app)
                _ = try await Fixture.complete(assignment.task.id, session: session, bytes: Fixture.response(for: session), on: app)
                return session
            }
            let bearer = try await FrozenTaskExportTests.exporter()
            let path = try await FrozenTaskExportTests.create(assignment.study, app: app, bearer: bearer)
            _ = try await FrozenTaskExportTests.execute(path, app: app, bearer: bearer)
            try await Self.apply(change, session: session, assignment: assignment, on: app)
            for part in ["", "/records", "/download"] {
                let read = try await app.sendRequest(.GET, path + part) { $0.bearerAuth(bearer) }
                #expect(read.status == (change == .laterConsent ? .ok : .forbidden))
            }
        }
    }
}
