// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
import TroveAPITypes
@testable import TroveServer
import VaporTesting


struct FrozenTaskExportAdoptionTests {
    private typealias Fixture = TaskCompletionFixture
    private typealias Export = FrozenTaskExportTests

    private static func submit(
        _ task: TaskOccurrenceStore.Item, session: Components.Schemas.TaskSession, owner: String, on app: Application
    ) async throws -> Components.Schemas.TaskCompletionReceipt {
        let bytes = try Fixture.response(for: session, identifier: "after-adoption")
        let response = try await Fixture.completeHTTP(task.id, session: session, bytes: bytes, bearer: owner, command: UUID(), on: app)
        try #require(response.status == .ok)
        return try Fixture.decode(Components.Schemas.TaskCompletionReceipt.self, from: response)
    }

    private static func checkFresh(
        _ assignment: Fixture.Assignment, session: Components.Schemas.TaskSession, owner: String, completes: Bool, on app: Application
    ) async throws {
        let task = assignment.task
        let version: Int64
        if completes {
            let receipt = try await submit(task, session: session, owner: owner, on: app)
            version = try await Export.completionVersion(receipt, on: app)
        } else {
            version = try await Export.fail(task, session: session, owner: owner, on: app).version
        }
        try await Export.checkImmutableAssignment(task, outcomeVersion: version, on: app)
        let bearer = try await Export.exporter()
        let fresh = try await Export.execute(try await Export.create(assignment.study, app: app, bearer: bearer), app: app, bearer: bearer)
        let member = try #require(fresh.members.first { $0.bundleId == task.id })
        #expect(member.taskStatus == (completes ? .completed : .failed) && member.taskStatusReason == nil)
        let line = try FrozenStudyExportTests.task(FrozenStudyExportTests.lines(fresh.data), id: task.id)
        #expect(line.resources.first?["status"]?.string == (completes ? "completed" : "failed"))
        #expect(line.resources.count == (completes ? 2 : 1))
        if completes {
            #expect(line.resources.last?["meta"]?["versionId"]?.string == String(version))
        }
    }

    @Test(arguments: [false, true])
    func lateOutcomePreservesTheEarlierAdoptionCancellation(completes: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, finite: true, sameDay: true)
            let task = assignment.task
            let owner = try await Fixture.token()
            let bearer = try await Export.exporter()
            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            let session = try await Fixture.startHTTPSession(task, owner: owner, language: "de", on: app)
            let enrollment = try task.enrollmentId.requireId()
            _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await ClinicalEventStoreTests.acceptConsent(enrollmentID: enrollment, on: app, revision: task.revision + 1)
            }

            let request = UUID()
            let path = try await Export.create(assignment.study, app: app, bearer: bearer, request: request)
            let earlier = try await Export.execute(path, app: app, bearer: bearer)
            let cancelled = try #require(earlier.members.first { $0.bundleId == task.id })
            try #require(cancelled.taskStatus == .cancelled && cancelled.taskStatusReason == nil)

            try await Self.checkFresh(assignment, session: session, owner: owner, completes: completes, on: app)
            let replayPath = try await Export.create(assignment.study, app: app, bearer: bearer, request: request)
            #expect(replayPath == path)
            let replay = try await Export.execute(replayPath, app: app, bearer: bearer)
            #expect(replay.members == earlier.members && replay.data == earlier.data)

            _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: enrollment)
            }
            let denied = try await app.sendRequest(.GET, path + "/download") { $0.bearerAuth(bearer) }
            #expect(denied.status == .forbidden)
        }
    }
}


extension FrozenTaskExportTests {
    static func completionVersion(_ receipt: Components.Schemas.TaskCompletionReceipt, on app: Application) async throws -> Int64 {
        let sql = try #require(app.db as? any SQLDatabase)
        let id = try receipt.id.requireId()
        let row = try #require(try await sql.raw(
            "SELECT version FROM task_completions WHERE id = \(bind: id) AND task_id = \(bind: receipt.taskId)"
        )
            .first())
        return try row.decode(column: "version", as: Int64.self)
    }

    static func checkImmutableAssignment(_ assignment: TaskOccurrenceStore.Item, outcomeVersion: Int64, on app: Application) async throws {
        #expect(outcomeVersion > assignment.version)
        let stored = try await TaskCompletionFixture.stored(assignment.id, on: app)
        #expect(stored.version == assignment.version)
        #expect(try TaskOccurrenceStore.decode(stored.projection) == assignment)
    }

    static func fail(
        _ task: TaskOccurrenceStore.Item, session: Components.Schemas.TaskSession, owner: String, on app: Application
    ) async throws -> Components.Schemas.TaskFailureReceipt {
        let failed = try await app.sendRequest(.POST, "\(apiBasePath)/participant/tasks/\(task.id)/failure") { request in
            request.bearerAuth(owner)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(session.id)\"")
            request.headers.replaceOrAdd(name: "Idempotency-Key", value: UUID().uuidString)
            try request.encodeJSONBody(["failedAt": TroveDateTranscoder().encode(TaskClock.now())])
        }
        try #require(failed.status == .ok)
        return try TaskCompletionFixture.decode(Components.Schemas.TaskFailureReceipt.self, from: failed)
    }

    /// Seeds a distinct synthetic row while preserving the original assignment and its database protections.
    static func insertMalformedOpening(
        _ opening: InvalidOpeningTime, alongside task: TaskOccurrenceStore.Item, on sql: any SQLDatabase
    ) async throws {
        let enrollment = try task.enrollmentId.requireId()
        let publication = try task.publicationId.requireId()
        let due = task.dueAt.addingTimeInterval(1)
        let id = try TaskOccurrenceID.make(enrollment: enrollment, publication: publication, schedule: task.scheduleId.requireId(), due: due)
        let row = try #require(try await sql.raw("""
            SELECT projection, (SELECT MAX(assigned_version) + 1 FROM task_occurrences WHERE enrollment_id = \(bind: enrollment)) AS next_version
            FROM task_occurrences WHERE id = \(bind: task.id)
            """)
            .first())
        let projection = try row.decode(column: "projection", as: String.self)
        let version = try row.decode(column: "next_version", as: Int64.self)
        var fields = try #require(try JSONSerialization.jsonObject(with: Data(projection.utf8)) as? [String: Any])
        fields["id"] = id
        fields["dueAt"] = try TroveDateTranscoder().encode(due)
        fields["version"] = version
        fields["opensAt"] = opening.value
        let modified = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        try await sql.raw("""
            INSERT INTO task_occurrences (id, enrollment_id, publication_id, due_at, cutoff_at, assigned_version, assigned_at, projection)
            SELECT \(bind: id), enrollment_id, publication_id, \(bind: due), cutoff_at, \(bind: version), assigned_at, \(bind: modified)
            FROM task_occurrences WHERE id = \(bind: task.id)
            """)
            .run()
    }
}
