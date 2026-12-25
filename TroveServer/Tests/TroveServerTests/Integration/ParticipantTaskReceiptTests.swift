// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import Testing
import TroveAPIServer
import TroveAPITypes
import VaporTesting

@testable import TroveServer


struct ParticipantTaskReceiptTests {
    private typealias Fixture = TaskCompletionFixture
    private typealias Receipt = Components.Schemas.TaskOutcomeReceipt

    private static func lookup(
        _ task: String, session: String, command: UUID, bearer: String?, on app: Application
    ) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.GET, "\(apiBasePath)/participant/tasks/\(task)/receipt") { request in
            request.bearerAuth(bearer)
            request.headers.replaceOrAdd(name: "If-Match", value: "\"\(session)\"")
            request.headers.replaceOrAdd(name: "Idempotency-Key", value: command.uuidString)
        }
    }

    private static func submit(
        _ session: Components.Schemas.TaskSession, command: UUID, owner: String, failure: Bool, on app: Application
    ) async throws -> (id: String, receipt: Receipt) {
        if failure {
            let response = try await app.sendRequest(.POST, "\(apiBasePath)/participant/tasks/\(session.taskId)/failure") { request in
                request.bearerAuth(owner)
                request.headers.replaceOrAdd(name: "If-Match", value: "\"\(session.id)\"")
                request.headers.replaceOrAdd(name: "Idempotency-Key", value: command.uuidString)
                try request.encodeJSONBody(["failedAt": TroveDateTranscoder().encode(TaskClock.now())])
            }
            try #require(response.status == .ok)
            let receipt = try Fixture.decode(Components.Schemas.TaskFailureReceipt.self, from: response)
            return (receipt.id, .TaskFailureReceipt(receipt))
        }
        let response = try await Fixture.completeHTTP(
            session.taskId, session: session, bytes: Fixture.response(for: session), bearer: owner, command: command, on: app
        )
        try #require(response.status == .ok)
        let receipt = try Fixture.decode(Components.Schemas.TaskCompletionReceipt.self, from: response)
        return (receipt.id, .TaskCompletionReceipt(receipt))
    }

    private static func domainCounts(on app: Application) async throws -> [Int] {
        var counts: [Int] = []
        for table in ["task_occurrences", "task_sessions", "task_completions", "task_failures", "task_excusals", "stored_artifacts"] {
            counts.append(try await Fixture.count(table, on: app))
        }
        let sql = try #require(app.db as? any SQLDatabase)
        counts.append(try await sql.raw("SELECT id FROM audit_events WHERE action != 'task.receipt.disclosure'").all().count)
        return counts
    }

    private static func title(of response: TestingHTTPResponse) throws -> String {
        try Fixture.decode(Components.Schemas.ProblemDetails.self, from: response).title
    }

    private static func disclosureCount(_ receiptID: String, on app: Application) async throws -> Int {
        let sql = try #require(app.db as? any SQLDatabase)
        return try await sql.raw("""
            SELECT id FROM audit_events
            WHERE action = 'task.receipt.disclosure' AND outcome = 'disclosure_intent' AND target_id = \(bind: receiptID.requireId())
            """)
            .all()
            .count
    }

    @Test(arguments: [false, true])
    func exactReceiptIsReadWithoutAnotherSubmission(failure: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let task = try await Fixture.assign(app: app, researcher: researcher).task
            let owner = try await Fixture.token()
            let command = UUID()
            let unconfirmed = try await Self.lookup(task.id, session: UUID().uuidString.lowercased(), command: command, bearer: owner, on: app)
            #expect(unconfirmed.status == .preconditionFailed)
            #expect(try Self.title(of: unconfirmed) == "Task Session Not Confirmed")
            let session = try await Fixture.startHTTPSession(task, owner: owner, language: "en-US", on: app)
            let pending = try await Self.lookup(task.id, session: session.id, command: command, bearer: owner, on: app)
            #expect(pending.status == .notFound)
            #expect(try Self.title(of: pending) == "Task Receipt Not Found")
            #expect(pending.headers.first(name: "Cache-Control") == "no-store")
            let accepted = try await Self.submit(session, command: command, owner: owner, failure: failure, on: app)
            let domainBefore = try await Self.domainCounts(on: app)
            let assignmentBefore = try await Fixture.stored(task.id, on: app)
            #expect(try await Self.disclosureCount(accepted.id, on: app) == 1)
            for _ in 0..<2 {
                let read = try await Self.lookup(task.id, session: session.id, command: command, bearer: owner, on: app)
                try #require(read.status == .ok)
                #expect(read.headers.first(name: "Cache-Control") == "no-store")
                #expect(try Fixture.decode(Receipt.self, from: read) == accepted.receipt)
            }
            #expect(try await Self.disclosureCount(accepted.id, on: app) == 3)
            #expect(try await Self.domainCounts(on: app) == domainBefore)
            let assignmentAfter = try await Fixture.stored(task.id, on: app)
            #expect(assignmentAfter.version == assignmentBefore.version && assignmentAfter.projection == assignmentBefore.projection)

            try await Fixture.failAudit(.taskReceiptDisclosure, on: app)
            let refused = try await Self.lookup(task.id, session: session.id, command: command, bearer: owner, on: app)
            #expect(refused.status == .internalServerError && !refused.body.string.contains(accepted.id))
            #expect(refused.headers.first(name: "Cache-Control") == "no-store")
            #expect(try await Self.disclosureCount(accepted.id, on: app) == 3)
        }
    }

    @Test(arguments: [false, true])
    func studyClosureAndEnrollmentEndPreserveAcceptedReceipts(failure: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, finite: true)
            let task = assignment.task
            let owner = try await Fixture.token()
            let session = try await Fixture.startHTTPSession(task, owner: owner, language: "en-US", on: app)
            let command = UUID()
            let accepted = try await Self.submit(session, command: command, owner: owner, failure: failure, on: app)
            try await StudyLifecycleFixture.apply(.closeDataCollection, study: assignment.study, researcher: researcher, on: app)
            let enrollmentID = try task.enrollmentId.requireId()
            for reconcile in [false, true] {
                if reconcile {
                    _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                        try await app.grove[ConsentService.self].taskPage(enrollmentID: enrollmentID, cursor: nil, limit: 100)
                    }
                }
                let recovered = try await Self.lookup(task.id, session: session.id, command: command, bearer: owner, on: app)
                try #require(recovered.status == .ok)
                #expect(try Fixture.decode(Receipt.self, from: recovered) == accepted.receipt)
            }
            let end = try #require(try await Enrollment.find(enrollmentID, on: app.db)?.endsAt)
            let service = app.grove[ConsentService.self]
            let afterEnd = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await TaskClock.$source.withValue({ end }) {
                    try await service.taskReceipt(task: task.id, session: session.id.requireId(), command: command)
                }
            }
            #expect(afterEnd == accepted.receipt)
            #expect(try await Self.disclosureCount(accepted.id, on: app) == 4)
        }
    }

    @Test(arguments: [false, true])
    func rejectsOtherCommandsSessionsAndAccountsAndStopsAtWithdrawal(failure: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let task = try await Fixture.assign(app: app, researcher: researcher).task
            let owner = try await Fixture.token()
            let session = try await Fixture.startHTTPSession(task, owner: owner, language: "en-US", on: app)
            let command = UUID()
            let accepted = try await Self.submit(session, command: command, owner: owner, failure: failure, on: app)
            _ = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: "foreign-participant")
            let foreign = try await Fixture.token(subject: "foreign-participant")
            let unknownTask = String(repeating: "a", count: 64)
            let notFound = try await Self.lookup(unknownTask, session: session.id, command: command, bearer: foreign, on: app)
            let otherCommand = try await Self.lookup(task.id, session: session.id, command: UUID(), bearer: owner, on: app)
            #expect(otherCommand.status == .conflict && !otherCommand.body.string.contains(accepted.id))
            let otherSession = try await Self.lookup(task.id, session: UUID().uuidString.lowercased(), command: command, bearer: owner, on: app)
            #expect(otherSession.status == .conflict && !otherSession.body.string.contains(accepted.id))
            let denied = try await Self.lookup(task.id, session: session.id, command: command, bearer: foreign, on: app)
            #expect(denied.status == .notFound && !denied.body.string.contains(accepted.id))
            #expect(denied.headers.first(name: "Cache-Control") == "no-store")
            #expect(try Self.title(of: denied) == "Not Found")
            #expect(try Fixture.decode(Components.Schemas.ProblemDetails.self, from: denied).detail
                == Fixture.decode(Components.Schemas.ProblemDetails.self, from: notFound).detail)
            let anonymous = try await Self.lookup(task.id, session: session.id, command: command, bearer: nil, on: app)
            #expect(anonymous.status == .unauthorized && !anonymous.body.string.contains(accepted.id))
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: task.enrollmentId.requireId())
            }
            let withdrawn = try await Self.lookup(task.id, session: session.id, command: command, bearer: owner, on: app)
            #expect(withdrawn.status == .conflict && !withdrawn.body.string.contains(accepted.id))
            #expect(try await Self.disclosureCount(accepted.id, on: app) == 1)
        }
    }

    /// The response, the receipt lookup and the export state the same time, also when the clock is finer than the database.
    @Test
    func aTimeFinerThanTheDatabaseStoresReadsTheSameEverywhere() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let task = assignment.task
            let service = app.grove[ConsentService.self]
            let session = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) { try await Fixture.start(task, on: app) }
            let command = UUID()
            let instant = Date().addingTimeInterval(1).flooredToMicrosecond
            let expected = try TroveDateTranscoder().encode(instant)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await TaskClock.$source.withValue({ instant.addingTimeInterval(0.000_000_7) }) {
                    let bytes = try Fixture.response(for: session)
                    let accepted = try await Fixture.complete(task.id, session: session, bytes: bytes, on: app, command: command)
                    #expect(try TroveDateTranscoder().encode(accepted.acceptedAt) == expected)
                    let receipt = try await service.taskReceipt(task: task.id, session: session.id.requireId(), command: command)
                    guard case .TaskCompletionReceipt(let stored) = receipt else {
                        Issue.record("The lookup did not return the completion")
                        return
                    }
                    #expect(try TroveDateTranscoder().encode(stored.acceptedAt) == expected)
                }
            }
            let path = try await FrozenTaskExportTests.capture(assignment.study, at: instant.addingTimeInterval(1), app: app)
            let export = try await FrozenTaskExportTests.execute(path, app: app, bearer: FrozenTaskExportTests.exporter())
            let exported = try FrozenStudyExportTests.task(FrozenStudyExportTests.lines(export.data), id: task.id)
            #expect(try #require(exported.resources.first)["lastModified"]?.string == expected)
        }
    }

    @Test
    func aWithdrawalTimeFinerThanTheDatabaseStoresReadsTheSameLater() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let enrollmentID = try await Fixture.assign(app: app, researcher: researcher).task.enrollmentId.requireId()
            let instant = Date().flooredToMicrosecond
            let withdrawn = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await TaskClock.$source.withValue({ instant.addingTimeInterval(0.000_000_7) }) {
                    try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: enrollmentID)
                }
            }
            let stored = try #require(try await Enrollment.find(enrollmentID, on: app.db)?.withdrawnAt)
            let expected = try TroveDateTranscoder().encode(instant)
            #expect(try TroveDateTranscoder().encode(#require(withdrawn.withdrawnAt)) == expected)
            #expect(try TroveDateTranscoder().encode(stored) == expected)
        }
    }
}
