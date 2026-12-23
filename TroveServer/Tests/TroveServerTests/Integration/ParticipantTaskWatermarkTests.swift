// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
import Vapor
import VaporTesting

@testable import TroveServer


struct ParticipantTaskWatermarkTests {
    private typealias Fixture = TaskCompletionFixture

    @Test
    func unreadAssignmentRemainsVisibleAtTheOriginalWatermark() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let enrollment = try assignment.task.enrollmentId.requireId()
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = app.grove[ConsentService.self]
                let full = try await service.taskPage(enrollmentID: enrollment, cursor: nil, limit: 100)
                let first = try await service.taskPage(enrollmentID: enrollment, cursor: nil, limit: 1)
                let continuation = try #require(first.nextCursor.flatMap(UUID.init(uuidString:)))
                let task = try #require(full.items.first { $0.version > (first.items.last?.version ?? 0) })
                let session = try await Fixture.start(task, on: app)
                let bytes = try Fixture.response(for: session)
                let command = UUID()
                let receipt = try await Fixture.complete(task.id, session: session, bytes: bytes, on: app, command: command)

                let rest = try await service.taskPage(enrollmentID: enrollment, cursor: continuation, limit: 100)
                #expect(rest.snapshotVersion == first.snapshotVersion)
                #expect(first.items + rest.items == full.items)
                #expect(rest.invalidated.isEmpty)
                let checkpoint = try #require(rest.checkpoint.flatMap(UUID.init(uuidString:)))
                let delta = try await service.taskPage(enrollmentID: enrollment, cursor: checkpoint, limit: 100)
                let completed = try #require(delta.items.first { $0.id == task.id })
                #expect(completed.state == .completed && completed.resultReferences == [receipt.id])
                #expect(completed.version > first.snapshotVersion)
                let stored = try await Fixture.stored(task.id, on: app)
                #expect(try TaskOccurrenceStore.decode(stored.projection) == task)
                #expect(stored.version == task.version)

                try await Self.checkSessionReplay(task, session: session, on: app)
                _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: enrollment)
                #expect(await Fixture.refuses(.conflict) {
                    try await Self.confirm(task, id: session.id.requireId(), at: session.startedAt, on: app)
                })
                #expect(await Fixture.refuses(.conflict) {
                    try await Fixture.complete(task.id, session: session, bytes: bytes, on: app, command: command)
                })
            }
        }
    }

    @Test
    func confirmedSessionReplaysAfterRejectedDirectWrites() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let task = assignment.task
                let enrollment = try task.enrollmentId.requireId()
                let page = try await app.grove[ConsentService.self].taskPage(enrollmentID: enrollment, cursor: nil, limit: 100)
                let other = try #require(page.items.first { $0.id != task.id })
                let session = try await Fixture.start(task, on: app)
                try await TaskHistoryFixture.checkConfirmationCannotBeRewritten(
                    session.id.requireId(), task: task.id, otherTask: other.id, on: app.db
                )
                try await Self.checkSessionReplay(task, session: session, on: app)
            }
        }
    }

    @Test
    func conflictingLaterVersionsLeaveRetainedSnapshotReadableButBlockNewCheckpoints() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let enrollment = try assignment.task.enrollmentId.requireId()
            let sql = try #require(app.db as? any SQLDatabase)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = app.grove[ConsentService.self]
                let first = try await service.taskPage(enrollmentID: enrollment, cursor: nil, limit: 1)
                let continuation = try #require(first.nextCursor.flatMap(UUID.init(uuidString:)))
                let original = try await service.taskPage(enrollmentID: enrollment, cursor: nil, limit: 100)
                let laterVersion = original.snapshotVersion + 1
                try #require(original.items.count >= 2)
                for item in original.items.prefix(2) {
                    try await Self.insertExcusal(task: item.id, version: laterVersion, on: sql)
                }

                let rest = try await service.taskPage(enrollmentID: enrollment, cursor: continuation, limit: 100)
                #expect(rest.snapshotVersion == first.snapshotVersion)
                #expect(first.items + rest.items == original.items)
                #expect(rest.invalidated.isEmpty)
                let checkpoint = try #require(rest.checkpoint.flatMap(UUID.init(uuidString:)))
                try await Self.checkCollisionRefusal(service, enrollment: enrollment, cursors: [nil, checkpoint], on: app)
            }
        }
    }

    @Test
    func excusalAtAnAssignedCheckpointVersionFailsWithoutCursorOrAudit() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let enrollment = try assignment.task.enrollmentId.requireId()
            let sql = try #require(app.db as? any SQLDatabase)
            let credential = try await Fixture.token()
            let path = "\(apiBasePath)/participant/enrollments/\(enrollment)/tasks"
            let response = try await app.sendRequest(.GET, "\(path)?limit=100") { $0.bearerAuth(credential) }
            try #require(response.status == .ok)
            let snapshot = try Fixture.decode(Components.Schemas.ParticipantTaskPage.self, from: response)
            let checkpoint = try #require(snapshot.checkpoint)
            let task = try #require(snapshot.items.first { $0.version == snapshot.snapshotVersion })
            try #require(task.state == .assigned)
            try await Self.insertExcusal(task: task.id, version: task.version, on: sql)

            let cursorCount = try await Fixture.count("task_sync_cursors", on: app)
            let auditCount = try await Fixture.count("audit_events", on: app)
            try await app.test(.GET, "\(path)?cursor=\(checkpoint)", beforeRequest: { $0.bearerAuth(credential) }) { response in
                #expect(response.status == .internalServerError)
            }
            #expect(try await Fixture.count("task_sync_cursors", on: app) == cursorCount)
            #expect(try await Fixture.count("audit_events", on: app) == auditCount)
        }
    }

    @Test
    func matchingLegacyExcusalCanShareItsAssignmentVersion() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let enrollment = try assignment.task.enrollmentId.requireId()
            let sql = try #require(app.db as? any SQLDatabase)
            var projection = assignment.task
            projection.state = .cancelled
            projection.statusReason = .excused
            let legacy = try await Self.insertPastDue(projection, on: app)
            try await Self.insertExcusal(task: legacy.id, version: legacy.version, on: sql)

            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = app.grove[ConsentService.self]
                let delta = try await service.taskPage(enrollmentID: enrollment, cursor: assignment.checkpoint, limit: 100)
                #expect(delta.items == [legacy])
                #expect(delta.invalidated.isEmpty)
                #expect(delta.snapshotVersion == legacy.version)
                let checkpoint = try #require(delta.checkpoint.flatMap(UUID.init(uuidString:)))
                let next = try await service.taskPage(enrollmentID: enrollment, cursor: checkpoint, limit: 100)
                #expect(next.snapshotVersion == legacy.version)
                #expect(next.items.isEmpty && next.invalidated.isEmpty)
                #expect(next.checkpoint != nil)
            }
        }
    }

    @Test
    func removalAndTerminalChangeOfOneOccurrenceCannotShareAVersion() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let enrollment = try assignment.task.enrollmentId.requireId()
            let sql = try #require(app.db as? any SQLDatabase)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = app.grove[ConsentService.self]
                let original = try await service.taskPage(enrollmentID: enrollment, cursor: nil, limit: 100)
                let checkpoint = try #require(original.checkpoint.flatMap(UUID.init(uuidString:)))
                let first = try await service.taskPage(enrollmentID: enrollment, cursor: nil, limit: 1)
                let olderSnapshot = try #require(first.nextCursor.flatMap(UUID.init(uuidString:)))
                let task = assignment.task.id
                let other = try #require(original.items.first { $0.id != task })
                let removal = original.snapshotVersion + 1
                let later = removal + 1
                try await sql.raw("""
                    UPDATE task_occurrences SET invalidated_version = \(bind: removal), invalidated_at = CURRENT_TIMESTAMP
                    WHERE id = \(bind: task)
                    """)
                    .run()
                try await Self.insertExcusal(task: other.id, version: later, on: sql)

                let pinnedSnapshot = try await service.taskPage(enrollmentID: enrollment, cursor: nil, limit: 1)
                let pinnedDelta = try await service.taskPage(enrollmentID: enrollment, cursor: checkpoint, limit: 1)
                #expect(pinnedSnapshot.snapshotVersion == later)
                #expect(pinnedDelta.snapshotVersion == later)
                #expect(pinnedDelta.invalidated == [task])
                let snapshotNext = try #require(pinnedSnapshot.nextCursor.flatMap(UUID.init(uuidString:)))
                let deltaNext = try #require(pinnedDelta.nextCursor.flatMap(UUID.init(uuidString:)))

                try await Self.insertExcusal(task: task, version: removal, on: sql)
                let rest = try await service.taskPage(enrollmentID: enrollment, cursor: olderSnapshot, limit: 100)
                #expect(rest.snapshotVersion == original.snapshotVersion)
                #expect(first.items + rest.items == original.items)
                #expect(rest.invalidated.isEmpty)

                try await Self.checkCollisionRefusal(
                    service, enrollment: enrollment, cursors: [nil, checkpoint, snapshotNext, deltaNext], on: app
                )
            }
        }
    }

    @Test
    func pastDueOpenEndedAssignmentIsRemovedButItsLateOutcomeRetainsItsHistory() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let enrollment = try assignment.task.enrollmentId.requireId()
            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = app.grove[ConsentService.self]
                let task = try await Self.insertPastDue(assignment.task, on: app)
                let start = try TaskOccurrenceStore.microseconds(Date())
                let original = try await service.taskPage(enrollmentID: enrollment, cursor: nil, limit: 100)
                #expect(original.items.contains(task))
                let checkpoint = try #require(original.checkpoint.flatMap(UUID.init(uuidString:)))

                let next = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: enrollment, on: app, revision: task.revision + 1)
                try #require(try #require(next.createdAt) > start && start > task.dueAt && task.cutoffAt == nil)
                let first = try await service.taskPage(enrollmentID: enrollment, cursor: checkpoint, limit: 1)
                #expect(!first.invalidated.contains(task.id))
                let continuation = try #require(first.nextCursor.flatMap(UUID.init(uuidString:)))
                try await Self.checkRemovalCannotBeCleared(task.id, on: app.db)
                let snapshot = try await Fixture.drain(service, enrollment: enrollment, from: nil)
                #expect(!snapshot.items.contains { $0.id == task.id })
                #expect(await Fixture.refuses(.conflict) {
                    try await Self.confirm(task, id: UUID(), at: Date(), on: app)
                })

                let session = try await Self.confirm(task, id: UUID(), at: start, on: app)
                #expect(UUID(uuidString: session.consentId) == assignment.consent)
                let sessionID = try session.id.requireId()
                let receipt = try await service.failTask(task: task.id, session: sessionID, command: UUID(), failedAt: start)
                let rest = try await Fixture.drain(service, enrollment: enrollment, from: continuation)
                #expect(rest.invalidated.filter { $0 == task.id }.count == 1)
                #expect(!rest.items.contains { $0.id == task.id })
                let current = try await Fixture.drain(service, enrollment: enrollment, from: checkpoint)
                #expect(!current.invalidated.contains(task.id))
                let failed = try #require(current.items.first { $0.id == task.id })
                #expect(failed.state == .failed && failed.version == receipt.version && failed.version > first.snapshotVersion)
            }
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires independent PostgreSQL row locks"))
    func concurrentSessionIDReuseAcrossEnrollmentsConflicts() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let secondSubject = "second-enrollment-participant"
            try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: secondSubject)
            let other = try await Self.secondParticipantTask(study: assignment.study, subject: secondSubject, on: app)
            try #require(other.enrollmentId != assignment.task.enrollmentId)
            let sql = try #require(app.db as? any SQLDatabase)
            try await Self.delaySessionInsertion(on: sql)
            let id = UUID()
            let startedAt = try TaskOccurrenceStore.microseconds(Date())
            async let first = Self.confirmHTTP(
                assignment.task, id: id, at: startedAt, bearer: Fixture.token(), on: app
            )
            async let second = Self.confirmHTTP(
                other, id: id, at: startedAt, bearer: Fixture.token(subject: secondSubject), on: app
            )
            let replies = try await [first, second]
            #expect(replies.map(\.status.code).sorted() == [200, 409])
            let accepted = try #require(replies.first { $0.status == .ok })
            let session = try Fixture.decode(Components.Schemas.TaskSession.self, from: accepted)
            let stored = try #require(try await sql.raw("SELECT task_id FROM task_sessions WHERE id = \(bind: id)").first())
            #expect(try stored.decode(column: "task_id", as: String.self) == session.taskId)
            #expect(try await Fixture.count("task_sessions", on: app) == 1)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE action = 'task.session.started'").all().count == 1)
        }
    }
}


extension ParticipantTaskWatermarkTests {
    private static func checkCollisionRefusal(
        _ service: ConsentService, enrollment: UUID, cursors: [UUID?], on app: Application
    ) async throws {
        let cursorCount = try await Fixture.count("task_sync_cursors", on: app)
        let auditCount = try await Fixture.count("audit_events", on: app)
        for cursor in cursors {
            await #expect {
                try await service.taskPage(enrollmentID: enrollment, cursor: cursor, limit: 1)
            } throws: { ($0 as? TroveServer.ServerError)?.detail == "Task history repeats a change version" }
        }
        #expect(try await Fixture.count("task_sync_cursors", on: app) == cursorCount)
        #expect(try await Fixture.count("audit_events", on: app) == auditCount)
    }

    private static func insertExcusal(task: String, version: Int64, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            INSERT INTO task_excusals (id, task_id, version, excused_at)
            VALUES (\(bind: UUID()), \(bind: task), \(bind: version), CURRENT_TIMESTAMP)
            """)
            .run()
    }

    private static func checkSessionReplay(
        _ task: TaskOccurrenceStore.Item, session: Components.Schemas.TaskSession, on app: Application
    ) async throws {
        let id = try session.id.requireId()
        #expect(try await confirm(task, id: id, at: session.startedAt, on: app) == session)
        let service = app.grove[ConsentService.self]
        #expect(await Fixture.refuses(.preconditionFailed) {
            try await service.startTaskSession(
                task: task.id, tag: "\"\(task.version + 1)\"", session: id, language: session.language, startedAt: session.startedAt
            )
        })
        #expect(await Fixture.refuses(.conflict) {
            try await Self.confirm(task, id: id, at: session.startedAt.addingTimeInterval(1), on: app)
        })
        #expect(await Fixture.refuses(.conflict) {
            try await service.startTaskSession(
                task: task.id,
                tag: "\"\(task.version)\"",
                session: id,
                language: try #require(LanguageTag(rawValue: "de")),
                startedAt: session.startedAt
            )
        })
        #expect(try await Fixture.count("task_sessions", on: app) == 1)
        let sql = try #require(app.db as? any SQLDatabase)
        #expect(try await sql.raw("SELECT id FROM audit_events WHERE action = 'task.session.started'").all().count == 1)
    }

    private static func insertPastDue(_ template: TaskOccurrenceStore.Item, on app: Application) async throws -> TaskOccurrenceStore.Item {
        let sql = try #require(app.db as? any SQLDatabase)
        let enrollment = try template.enrollmentId.requireId()
        let publication = try template.publicationId.requireId()
        let row = try #require(try await sql.raw(
            "SELECT MAX(assigned_version) AS version FROM task_occurrences WHERE enrollment_id = \(bind: enrollment)"
        )
            .first())
        var item = template
        item.dueAt = try TaskOccurrenceStore.microseconds(Date().addingTimeInterval(-60))
        item.id = try TaskOccurrenceID.make(
            enrollment: enrollment, publication: publication, schedule: template.scheduleId.requireId(), due: item.dueAt
        )
        item.version = try row.decode(column: "version", as: Int64.self) + 1
        let projection = try TaskOccurrenceStore.encode(item)
        try await sql.raw("""
            INSERT INTO task_occurrences (id, enrollment_id, publication_id, due_at, assigned_version, assigned_at, projection)
            VALUES (\(bind: item.id), \(bind: enrollment), \(bind: publication), \(bind: item.dueAt), \(bind: item.version),
                \(bind: item.assignedAt), \(bind: projection))
            """)
            .run()
        return item
    }

    private static func secondParticipantTask(study: UUID, subject: String, on app: Application) async throws -> TaskOccurrenceStore.Item {
        let participant = AuthContext(
            issuer: TestApp.participantIssuer,
            subject: subject,
            email: "second@example.test",
            roles: [TestApp.participantRole],
            groups: [],
            researcherRole: TestApp.researcherRole,
            participantRole: TestApp.participantRole
        )
        return try await AuthContext.$current.withValue(participant) {
            let enrollment = try await app.grove[ParticipantEnrollmentService.self].enroll(studyId: study, invitationCode: nil)
            let id = try enrollment.requireID()
            _ = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: id, on: app)
            let page = try await app.grove[ConsentService.self].taskPage(enrollmentID: id, cursor: nil, limit: 1)
            return try #require(page.items.first)
        }
    }

    private static func delaySessionInsertion(on sql: any SQLDatabase) async throws {
        // Widen the overlap before the uniqueness check without taking an enrollment lock in the fixture.
        try await sql.raw("""
            CREATE FUNCTION delay_task_session_insert() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN PERFORM pg_sleep(0.2); RETURN NEW; END;
            $$
            """)
            .run()
        try await sql.raw("""
            CREATE TRIGGER delay_insert BEFORE INSERT ON task_sessions
            FOR EACH ROW EXECUTE FUNCTION delay_task_session_insert()
            """)
            .run()
    }

    private static func checkRemovalCannotBeCleared(_ task: String, on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        await #expect {
            try await sql.raw("""
                UPDATE task_occurrences SET invalidated_version = NULL, invalidated_at = NULL WHERE id = \(bind: task)
                """)
                .run()
        } throws: { TaskHistoryFixture.isInvalidationConflict($0) }
    }

    private static func confirmHTTP(
        _ task: TaskOccurrenceStore.Item, id: UUID, at startedAt: Date, bearer: String, on app: Application
    ) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.POST, "\(apiBasePath)/participant/tasks/\(task.id)/session") { request in
            request.bearerAuth(bearer)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(task.version)\"")
            try request.encodeJSONBody(["id": id.uuidString, "language": "en-US", "startedAt": TroveDateTranscoder().encode(startedAt)])
        }
    }

    private static func confirm(
        _ task: TaskOccurrenceStore.Item, id: UUID, at startedAt: Date, on app: Application
    ) async throws -> Components.Schemas.TaskSession {
        try await app.grove[ConsentService.self].startTaskSession(
            task: task.id, tag: "\"\(task.version)\"", session: id, language: try #require(LanguageTag(rawValue: "en-US")), startedAt: startedAt
        )
    }
}
