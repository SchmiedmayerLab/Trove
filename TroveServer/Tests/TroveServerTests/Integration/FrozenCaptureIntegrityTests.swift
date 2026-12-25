// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPITypes
@testable import TroveServer
import VaporTesting


struct FrozenCaptureIntegrityTests {
    private typealias Fixture = TaskCompletionFixture

    private enum Kind: String {
        case event, task
    }

    private static let groups = ["/Test Group/researcher", "/Test Group/data-reader", "/Test Group/principal-investigator"]

    @Test
    func typedCaptureWithoutScopeCannotDiscloseItsManifest() async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: FrozenStudyExportTests.live) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let study = fixture.studyIDs[0]
            let job = UUID()
            let request = UUID()
            let payload: [String: Any] = [
                "id": job.uuidString,
                "studyID": study.uuidString,
                "projectionSeed": UUID().uuidString,
                "capturedAt": Date().timeIntervalSinceReferenceDate,
                "versions": "current"
            ]
            let header = try JSONSerialization.data(withJSONObject: payload)
            try await app.db.transaction { database in
                let sql = try #require(database as? any SQLDatabase)
                try await sql.raw("INSERT INTO study_export_capture_builds (job_id) VALUES (\(bind: job))").run()
                try await sql.raw("""
                    INSERT INTO study_export_jobs (id, study_id, request_id, membership)
                    VALUES (\(bind: job), \(bind: study), \(bind: request), \(bind: header))
                    """)
                    .run()
            }
            let path = "\(apiBasePath)/studies/\(study)/exports/\(job)"
            let rejected = try await app.sendRequest(.GET, path, beforeRequest: { $0.bearerAuth(bearer) })
            #expect(rejected.status == .internalServerError)
        }
    }

    @Test
    func capturedGrantWithAnAlteredRevisionIsRefused() async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: FrozenStudyExportTests.live) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            _ = try await StudyDataFixture.accept(fixture, on: app)
            let study = fixture.studyIDs[0]
            let original = try await FrozenStudyExportTests.create(study: study, request: UUID(), app: app, bearer: bearer)
            try #require(original.status == .ok)
            let jobID = try FrozenStudyExportTests.manifest(original).id.requireId()
            let cloned = try await Self.clone(study: study, job: jobID, kind: .event, app: app) { members in
                let member = try #require(members.first)
                var grants = try #require(member["grants"] as? [[String: Any]])
                let revision = try #require(grants.first?["revision"] as? Int)
                grants[0]["revision"] = revision + 1
                var changed = member
                changed["grants"] = grants
                return [changed]
            }
            #expect(try await Self.refusal(study: study, job: cloned, app: app) == .forbidden)
        }
    }

    @Test(arguments: ["date-first", "missing-first", "different-dates", "last-page"])
    func inconsistentEnrollmentEndsRefuseBothMemberOrders(mismatch: String) async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: FrozenStudyExportTests.live) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let study = fixture.studyIDs[0]
            let count = mismatch == "last-page" ? 17 : 2
            for sequence in 1...count {
                try await StudyDataFixture.accept(fixture, on: app, sequence: UInt64(sequence), recordID: "record-\(sequence)")
            }
            let created = try await FrozenStudyExportTests.create(study: study, request: UUID(), app: app, bearer: bearer)
            try #require(created.status == .ok)
            let id = try FrozenStudyExportTests.manifest(created).id.requireId()
            let cloned = try await Self.clone(study: study, job: id, kind: .event, app: app, sourceCount: count) { members in
                try #require(members.count == count)
                var changed = members
                changed[0]["enrollmentEnd"] = ["missing-first", "last-page"].contains(mismatch) ? nil : 900_000_000
                changed[count - 1]["enrollmentEnd"] = mismatch == "date-first" ? nil : 900_000_001
                return changed
            }
            #expect(try await Self.refusal(study: study, job: cloned, app: app) == .internalServerError)
        }
    }

    @Test
    func projectionPagesKeepAllOutputsOfAnEventTogether() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await Self.seedEvents(fixture, on: app)
            let study = fixture.studyIDs[0]
            try await app.db.transaction { database in
                let query = StudyDataQuery(database: database)
                let all = try await query.page(studyID: study)
                let fence = try await query.fence(all, studyID: study)
                try #require(fence.page.outputs.count == 72)
                let header = ExportMembership.Header(
                    studyID: study, id: UUID(), projectionSeed: UUID(), capturedAt: Date(), versions: .current, scope: ExportScope.full
                )
                let snapshot = ExportMembership(
                    header: header,
                    outputs: fence.page.outputs,
                    grants: Set(fence.grants.map(ExportMembership.Grant.init)),
                    enrollmentEnds: Dictionary(uniqueKeysWithValues: fence.enrollments.compactMap { enrollment in
                        enrollment.endsAt.map { (enrollment.id, $0) }
                    }),
                    receiving: []
                )
                let scope = try ExportScope(header.scope)
                var pages: [[StudyDataQuery.Output]] = []
                try await query.forEachFrozenPage(snapshot, scope: scope) { page in
                    pages.append(page.page.outputs)
                }
                #expect(pages.map(\.count) == [71, 1])
                #expect(pages.flatMap { $0 } == fence.page.outputs)
            }
        }
    }

    @Test
    func readyExportRejectsRetractionOnTheLastClinicalPage() async throws {
        let storage = RecordingDownloadStorage()
        try await TestApp.withApp(
            token: .researcher(groups: Self.groups), storageProvider: storage, grantorAuthority: FrozenStudyExportTests.live
        ) { app, bearer in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let study = fixture.studyIDs[0]
            let first = try await StudyDataFixture.accept(fixture, on: app, sequence: 1, recordID: "oldest")
            let sql = try #require(app.db as? any SQLDatabase)
            let source = try #require(try await sql.raw("SELECT id FROM clinical_events").first())
            let oldest = try source.decode(column: "id", as: UUID.self)
            for sequence in 2...101 {
                try await StudyDataFixture.accept(fixture, on: app, sequence: UInt64(sequence), recordID: "record-\(sequence)")
            }
            let created = try await FrozenStudyExportTests.create(study: study, request: UUID(), app: app, bearer: bearer)
            try #require(created.status == .ok)
            let manifest = try FrozenStudyExportTests.manifest(created)
            #expect(manifest.outputCount == 101)
            let jobID = try manifest.id.requireId()
            try await Self.requireLastEvent(job: jobID, event: oldest, on: sql)
            let path = "\(apiBasePath)/studies/\(study)/exports/\(jobID)"
            let executed = try await app.sendRequest(.POST, path + "/execution?background=false") { $0.bearerAuth(bearer) }
            try #require(executed.status == .ok)
            try await Self.requireLastIndexPage(path, app: app, bearer: bearer)
            let download = try await app.sendRequest(.GET, path + "/download") { $0.bearerAuth(bearer) }
            try #require(download.status == .ok)
            await storage.reset()
            let disclosures = try await sql.raw("SELECT id FROM audit_events WHERE action = 'study.export.disclosure'").all().count
            try await StudyDataFixture.retract(first, fixture: fixture, on: app, sequence: 200)
            for part in ["", "/records", "/download"] {
                let denied = try await app.sendRequest(.GET, path + part, beforeRequest: { $0.bearerAuth(bearer) })
                #expect(denied.status == .forbidden)
            }
            #expect(await storage.reads == 0)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE action = 'study.export.disclosure'").all().count == disclosures)
        }
    }

    @Test
    func duplicateTaskAtTwoSealedOrdinalsIsRefused() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let bearer = try await FrozenTaskExportTests.exporter()
            let original = try await FrozenStudyExportTests.create(study: assignment.study, request: UUID(), app: app, bearer: bearer)
            try #require(original.status == .ok)
            let jobID = try FrozenStudyExportTests.manifest(original).id.requireId()
            let cloned = try await Self.clone(study: assignment.study, job: jobID, kind: .task, app: app) { members in
                let task = try #require(members.first)
                return [task, task]
            }
            let path = "\(apiBasePath)/studies/\(assignment.study)/exports/\(cloned)"
            let rejected = try await app.sendRequest(.GET, path, beforeRequest: { $0.bearerAuth(bearer) })
            #expect(rejected.status == .internalServerError)
        }
    }

    @Test
    func taskRevisionIndexMustMatchSealedEvidence() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let bearer = try await FrozenTaskExportTests.exporter()
            let original = try await FrozenStudyExportTests.create(study: assignment.study, request: UUID(), app: app, bearer: bearer)
            try #require(original.status == .ok)
            let jobID = try FrozenStudyExportTests.manifest(original).id.requireId()
            let cloned = try await Self.clone(study: assignment.study, job: jobID, kind: .task, app: app, metadataRevision: 2) { $0 }
            let path = "\(apiBasePath)/studies/\(assignment.study)/exports/\(cloned)"
            let rejected = try await app.sendRequest(.GET, path, beforeRequest: { $0.bearerAuth(bearer) })
            #expect(rejected.status == .internalServerError)
        }
    }

    @Test
    func captureThatExcludesTasksCannotDiscloseOne() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let bearer = try await FrozenTaskExportTests.exporter()
            let original = try await FrozenStudyExportTests.create(study: assignment.study, request: UUID(), app: app, bearer: bearer)
            try #require(original.status == .ok)
            let jobID = try FrozenStudyExportTests.manifest(original).id.requireId()
            let cloned = try await Self.clone(study: assignment.study, job: jobID, kind: .task, app: app, excludeTasks: true) { $0 }
            let path = "\(apiBasePath)/studies/\(assignment.study)/exports/\(cloned)"
            let rejected = try await app.sendRequest(.GET, path, beforeRequest: { $0.bearerAuth(bearer) })
            #expect(rejected.status == .forbidden)
        }
    }

    @Test
    func changingFailedSessionLanguageRefusesFrozenReplay() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let owner = try await Fixture.token()
            let session = try await Fixture.startHTTPSession(assignment.task, owner: owner, language: "en-US", on: app)
            let failure = try await app.sendRequest(.POST, "\(apiBasePath)/participant/tasks/\(assignment.task.id)/failure") { request in
                request.bearerAuth(owner)
                request.headers.replaceOrAdd(name: "If-Match", value: "\"\(session.id)\"")
                request.headers.replaceOrAdd(name: "Idempotency-Key", value: UUID().uuidString)
                try request.encodeJSONBody(["failedAt": TroveDateTranscoder().encode(TaskClock.now())])
            }
            try #require(failure.status == .ok)
            let bearer = try await FrozenTaskExportTests.exporter()
            let path = try await FrozenTaskExportTests.create(assignment.study, app: app, bearer: bearer)
            let sql = try #require(app.db as? any SQLDatabase)
            let task = assignment.task.id
            let row = try #require(try await sql.raw("SELECT evidence FROM task_sessions WHERE task_id = \(bind: task)").first())
            let json = try row.decode(column: "evidence", as: String.self)
            var evidence = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            try #require(evidence["language"] as? String == "en-US")
            evidence["language"] = "de"
            let changed = String(decoding: try JSONSerialization.data(withJSONObject: evidence), as: UTF8.self)
            try await TaskHistoryFixture.corruptSession(on: app.db, update: "UPDATE task_sessions SET evidence = \(bind: changed) WHERE task_id = \(bind: task)")

            // The current admission still decodes and the failure time has not changed.
            try await app.db.transaction { database in
                let members = try await TaskExportMember.select(study: assignment.study, ids: [task], on: database)
                #expect(members.first?.status == .failed)
            }
            let rejected = try await app.sendRequest(.GET, path, beforeRequest: { $0.bearerAuth(bearer) })
            #expect(rejected.status == .forbidden)

            // A different consent identifier must also be refused at initial capture.
            evidence["language"] = "en-US"
            evidence["consentID"] = UUID().uuidString
            let unbound = String(decoding: try JSONSerialization.data(withJSONObject: evidence), as: UTF8.self)
            try await TaskHistoryFixture.corruptSession(on: app.db, update: "UPDATE task_sessions SET evidence = \(bind: unbound) WHERE task_id = \(bind: task)")
            let refused = try await FrozenStudyExportTests.create(study: assignment.study, request: UUID(), app: app, bearer: bearer)
            #expect(refused.status == .forbidden)
        }
    }
}


extension FrozenCaptureIntegrityTests {
    private struct OriginalMembers {
        let participant: UUID
        let enrollment: UUID
        let body: [[String: Any]]
    }

    /// Runs the check of every member as preparation does.
    static func refusal(study: UUID, job: UUID, app: Application) async throws -> HTTPResponseStatus? {
        let service = app.grove[StudyService.self]
        do {
            try await app.db.transaction { database in
                let sql = try #require(database as? any SQLDatabase)
                let receipt = try await StudyExportCaptureStore(sql: sql).receipt(studyID: study, id: job)
                _ = try await service.authorizeExport(
                    receipt, actor: StudyExportOmissionCountTests.downloadResearcher, on: database, sql: sql
                )
            }
            return nil
        } catch let error as TroveServer.ServerError {
            return HTTPResponseStatus(statusCode: error.status.code)
        }
    }

    /// Creates a malformed but fully sealed copy in the test database, without bypassing the immutability guards.
    private static func clone(
        study: UUID,
        job: UUID,
        kind: Kind,
        app: Application,
        sourceCount: Int = 1,
        excludeTasks: Bool = false,
        metadataRevision: Int = 1,
        retainTasks: Bool = false,
        alter: @escaping @Sendable ([[String: Any]]) throws -> [[String: Any]]
    ) async throws -> UUID {
        let copy = UUID()
        let request = UUID()
        try await app.db.transaction { database in
            let sql = try #require(database as? any SQLDatabase)
            let original = try #require(try await sql.raw("""
                SELECT membership, event_count, task_count, output_count FROM study_export_jobs WHERE id = \(bind: job)
                """)
                .first())
            let header = try original.decode(column: "membership", as: Data.self)
            let copyHeader = try Self.copiedHeader(header, id: copy, excludeTasks: excludeTasks)
            let input = try await Self.originalMembers(of: job, kind: kind, limit: sourceCount, on: sql)
            let members = try alter(input.body)
            try await sql.raw("INSERT INTO study_export_capture_builds (job_id) VALUES (\(bind: copy))").run()
            for (offset, fields) in members.enumerated() {
                let revision: Int? = kind == .task ? metadataRevision : nil
                try await sql.raw("""
                    INSERT INTO study_export_capture_members
                        (job_id, kind, ordinal, participant_id, enrollment_id, member, task_revision, record_id)
                    VALUES (\(bind: copy), \(bind: kind.rawValue), \(bind: Int64(offset) + 1), \(bind: input.participant), \(bind: input.enrollment),
                        \(bind: JSONSerialization.data(withJSONObject: fields)), \(bind: revision), \(bind: Self.record(of: fields, kind: kind)))
                    """)
                    .run()
            }
            let eventCount = kind == .event ? Int64(members.count) : 0
            var taskCount = kind == .task ? Int64(members.count) : 0
            var outputCount = try Self.outputCount(members, kind: kind)
            if retainTasks {
                let originalEvents = try original.decode(column: "event_count", as: Int64.self)
                try #require(kind == .event && Int64(input.body.count) == originalEvents)
                let retained = try await Self.copyTasks(from: job, to: copy, receipt: original, events: input.body, on: sql)
                taskCount = retained.tasks
                outputCount += retained.outputs
            }
            try await sql.raw("""
                INSERT INTO study_export_jobs (id, study_id, request_id, membership, event_count, task_count, output_count)
                VALUES (\(bind: copy), \(bind: study), \(bind: request), \(bind: copyHeader), \(bind: eventCount), \(bind: taskCount), \(bind: outputCount))
                """)
                .run()
        }
        return copy
    }

    private static func record(of member: [String: Any], kind: Kind) -> UUID? {
        guard kind == .event else {
            return nil
        }
        let output = (member["outputs"] as? [[String: Any]])?.first
        return (output?["recordID"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
    }

    private static func outputCount(_ members: [[String: Any]], kind: Kind) throws -> Int {
        try members.reduce(into: 0) { count, member in
            switch kind {
            case .event: count += try #require(member["outputs"] as? [Any]).count
            case .task: count += try #require(member["task"] as? [String: Any])["completion"] == nil ? 1 : 2
            }
        }
    }

    private static func copyTasks(
        from job: UUID, to copy: UUID, receipt: any SQLRow, events: [[String: Any]], on sql: any SQLDatabase
    ) async throws -> (tasks: Int64, outputs: Int) {
        let taskCount = try receipt.decode(column: "task_count", as: Int64.self)
        try #require(taskCount > 0)
        let eventOutputs = try Self.outputCount(events, kind: .event)
        let outputs = try receipt.decode(column: "output_count", as: Int.self) - eventOutputs
        try await sql.raw("""
            INSERT INTO study_export_capture_members (job_id, kind, ordinal, participant_id, enrollment_id, member, task_revision)
            SELECT \(bind: copy), kind, ordinal, participant_id, enrollment_id, member, task_revision
            FROM study_export_capture_members WHERE job_id = \(bind: job) AND kind = 'task'
            """)
            .run()
        return (taskCount, outputs)
    }

    private static func originalMembers(
        of job: UUID, kind: Kind, limit: Int, on sql: any SQLDatabase
    ) async throws -> OriginalMembers {
        let rows = try await sql.raw("""
            SELECT participant_id, enrollment_id, member FROM study_export_capture_members
            WHERE job_id = \(bind: job) AND kind = \(bind: kind.rawValue) ORDER BY ordinal LIMIT \(bind: limit)
            """)
            .all()
        let first = try #require(rows.first)
        let participant = try first.decode(column: "participant_id", as: UUID.self)
        let enrollment = try first.decode(column: "enrollment_id", as: UUID.self)
        let body = try rows.map { row in
            try #require(try row.decode(column: "participant_id", as: UUID.self) == participant)
            try #require(try row.decode(column: "enrollment_id", as: UUID.self) == enrollment)
            let bytes = try row.decode(column: "member", as: Data.self)
            return try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        }
        return .init(participant: participant, enrollment: enrollment, body: body)
    }

    private static func requireLastIndexPage(_ path: String, app: Application, bearer: String?) async throws {
        let firstPage = try await app.sendRequest(.GET, path + "/records?limit=100") { $0.bearerAuth(bearer) }
        try #require(firstPage.status == .ok)
        let index = try firstPage.content.decode(Components.Schemas.FrozenExportPage.self)
        let next = try #require(index.nextOffset)
        try #require(index.members.count == 100 && next == 100)
        let lastPage = try await app.sendRequest(.GET, path + "/records?offset=\(next)&limit=100") { $0.bearerAuth(bearer) }
        try #require(lastPage.status == .ok)
        let tail = try lastPage.content.decode(Components.Schemas.FrozenExportPage.self)
        try #require(tail.members.map(\.line) == [101] && tail.nextOffset == nil)
    }

    private static func requireLastEvent(job: UUID, event oldest: UUID, on sql: any SQLDatabase) async throws {
        let last = try #require(try await sql.raw("""
            SELECT member FROM study_export_capture_members WHERE job_id = \(bind: job) AND kind = 'event' AND ordinal = 101
            """)
            .first())
        let bytes = try last.decode(column: "member", as: Data.self)
        let member = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let outputs = try #require(member["outputs"] as? [[String: Any]])
        let event = try #require(outputs.first?["eventID"] as? String)
        try #require(UUID(uuidString: event) == oldest)
    }

    private static func seedEvents(_ fixture: ClinicalEventStoreTests.Fixture, on app: Application) async throws {
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            let store = ClinicalEventStore(database: app.db)
            for (sequence, count) in [(1, 1), (2, 70), (3, 1)] {
                let event = try ClinicalRecordStoreTests.event(
                    source: fixture.source,
                    sequence: sequence,
                    version: "1",
                    record: "event-\(sequence)",
                    outputs: (1...count).map { "member-\(sequence)-\($0)" }
                )
                _ = try await store.accept(
                    event, sourceID: fixture.source.id, targets: fixture.targets(for: event), installation: fixture.installation
                )
            }
        }
    }

    private static func copiedHeader(_ header: Data, id: UUID, excludeTasks: Bool) throws -> Data {
        var fields = try #require(try JSONSerialization.jsonObject(with: header) as? [String: Any])
        fields["id"] = id.uuidString
        if excludeTasks {
            var scope = try #require(fields["scope"] as? [String: Any])
            scope["tasksAndQuestionnaires"] = false
            fields["scope"] = scope
        }
        return try JSONSerialization.data(withJSONObject: fields)
    }
}


extension FrozenCaptureIntegrityTests {
    @Test
    func inconsistentEnrollmentEndBetweenTaskAndClinicalMembersRefusesDisclosure() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(
                app: app,
                researcher: researcher,
                dueOnEnrollment: true,
                collectionRequirements: [.nativeHeartRate()]
            )
            let registration = UUID()
            let source = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await app.grove[SourceBindingService.self].registerSource(registrationID: registration)
            }
            let fixture = try ClinicalEventStoreTests.Fixture(
                source: source,
                installationID: registration,
                studyIDs: [assignment.study],
                enrollmentIDs: [assignment.task.enrollmentId.requireId()],
                consentIDs: [assignment.consent],
                installation: SourceBindingFixture.proof(registration)
            )
            _ = try await StudyDataFixture.accept(fixture, on: app, studies: [0])
            let bearer = try await FrozenTaskExportTests.exporter()
            let created = try await FrozenStudyExportTests.create(study: assignment.study, request: UUID(), app: app, bearer: bearer)
            try #require(created.status == .ok)
            let id = try FrozenStudyExportTests.manifest(created).id.requireId()
            let cloned = try await Self.clone(study: assignment.study, job: id, kind: .event, app: app, retainTasks: true) { members in
                var event = try #require(members.first)
                try #require(event["enrollmentEnd"] == nil)
                event["enrollmentEnd"] = 900_000_000
                return [event]
            }
            let base = "\(apiBasePath)/studies/\(assignment.study)/exports/"
            let valid = try await app.sendRequest(.GET, base + id.uuidString) { $0.bearerAuth(bearer) }
            try #require(valid.status == .ok)
            #expect(try await Self.refusal(study: assignment.study, job: cloned, app: app) == .internalServerError)
        }
    }
}
