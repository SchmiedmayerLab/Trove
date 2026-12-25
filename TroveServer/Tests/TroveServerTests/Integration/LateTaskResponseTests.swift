// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import Foundation
import SQLKit
import Testing
import TroveAPIServer
import VaporTesting


@testable import TroveServer


/// Work recorded before the enrollment end is accepted until the study closes data collection.
struct LateTaskResponseTests {
    private typealias Fixture = TaskCompletionFixture
    private typealias Receipt = Components.Schemas.TaskOutcomeReceipt

    /// A session and its outcome as the device recorded them offline.
    private struct Offline {
        let task: TaskOccurrenceStore.Item
        let failure: Bool
        let session = UUID()
        let command = UUID()
        let startedAt: Date
        let recordedAt: Date

        /// Starts a minute and records half a minute before the enrollment end, unless given other times.
        init(_ task: TaskOccurrenceStore.Item, failure: Bool = false, startedAt: Date? = nil, recordedAt: Date? = nil) throws {
            let end = try #require(task.cutoffAt).flooredToSecond
            self.task = task
            self.failure = failure
            self.startedAt = startedAt ?? end.addingTimeInterval(-60)
            self.recordedAt = recordedAt ?? end.addingTimeInterval(-30)
        }

        func confirm(on app: Application) async throws -> Components.Schemas.TaskSession {
            try await app.grove[ConsentService.self].startTaskSession(
                task: task.id,
                tag: "\"\(task.version)\"",
                session: session,
                language: try #require(LanguageTag(rawValue: "en-US")),
                startedAt: startedAt
            )
        }

        /// Sends the outcome of the confirmed session with its original command.
        func submit(_ confirmed: Components.Schemas.TaskSession, on app: Application) async throws -> Receipt {
            if failure {
                return try await .TaskFailureReceipt(app.grove[ConsentService.self].failTask(
                    task: task.id, session: session, command: command, failedAt: recordedAt
                ))
            }
            let bytes = try Fixture.response(for: confirmed, authored: TroveDateTranscoder().encode(recordedAt))
            return try await .TaskCompletionReceipt(Fixture.complete(task.id, session: confirmed, bytes: bytes, on: app, command: command))
        }
    }

    /// Runs as the participant thirty days after the enrollment ended.
    private static func late<Value: Sendable>(
        _ task: TaskOccurrenceStore.Item, _ body: @Sendable (Date) async throws -> Value
    ) async throws -> Value {
        let now = try #require(task.cutoffAt).flooredToSecond.addingTimeInterval(30 * 86_400)
        return try await TaskClock.$source.withValue({ now }) {
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) { try await body(now) }
        }
    }

    private static func problem(_ body: () async throws -> some Any) async -> TroveServer.ServerError? {
        do {
            _ = try await body()
            return nil
        } catch {
            return error as? TroveServer.ServerError
        }
    }

    static func excuse(_ assignment: TaskCompletionFixture.Assignment, on app: Application) async throws -> TaskOccurrenceStore.Item {
        try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
            try await app.grove[ConsentService.self].excuseTask(
                studyID: assignment.study, task: assignment.task.id, tag: "\"\(assignment.task.version)\""
            )
        }
    }

    @Test(arguments: [false, true])
    func offlineOutcomeIsAcceptedAfterTheEndAndReplaysItsReceipt(failure: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, finite: true)
            let task = assignment.task
            let offline = try Offline(task, failure: failure)
            let exportPath = try await Self.late(task) { now in
                let session = try await offline.confirm(on: app)
                #expect(UUID(uuidString: session.consentId) == assignment.consent)
                #expect(session.startedAt == offline.startedAt && session.performanceWindow.end == task.cutoffAt)
                let receipt = try await offline.submit(session, on: app)
                if case .TaskCompletionReceipt(let completion) = receipt {
                    #expect(completion.acceptedAt == now && completion.revision == task.revision)
                }
                // A lost reply is followed by the same confirmation and the same command.
                #expect(try await offline.confirm(on: app) == session)
                #expect(try await offline.submit(session, on: app) == receipt)
                let lookup = try await app.grove[ConsentService.self].taskReceipt(
                    task: task.id, session: offline.session, command: offline.command
                )
                #expect(lookup == receipt)
                return try await FrozenTaskExportTests.capture(assignment.study, at: now.addingTimeInterval(1), app: app)
            }
            #expect(try await Fixture.count(failure ? "task_failures" : "task_completions", on: app) == 1)
            let visible = try await Fixture.visible(task, on: app)
            #expect(visible.state == (failure ? .failed : .completed))
            let export = try await FrozenTaskExportTests.execute(exportPath, app: app, bearer: FrozenTaskExportTests.exporter())
            let exported = try FrozenStudyExportTests.task(FrozenStudyExportTests.lines(export.data), id: task.id)
            #expect(exported.resources.first?["status"]?.string == (failure ? "failed" : "completed"))
        }
    }

    @Test
    func workRecordedAtOrAfterTheEndIsRefused() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let task = try await Fixture.assign(app: app, researcher: researcher, finite: true).task
            let end = try #require(task.cutoffAt)
            try await Self.late(task) { _ in
                let started = try Offline(task, startedAt: end)
                let start = await Self.problem { try await started.confirm(on: app) }
                #expect(start?.status == .conflict && start?.detail == "The task is outside its completion window")
                #expect(try await Fixture.count("task_sessions", on: app) == 0)

                let response = try Offline(task, recordedAt: end)
                let session = try await response.confirm(on: app)
                #expect(await Self.problem { try await response.submit(session, on: app) }?.detail == TaskResultEvidence.invalidOutput.detail)
                let failure = await Self.problem {
                    try await app.grove[ConsentService.self].failTask(
                        task: task.id, session: response.session, command: response.command, failedAt: end
                    )
                }
                #expect(failure?.status == .conflict && failure?.detail == "The task is outside its completion window")
            }
            #expect(try await Fixture.count("task_completions", on: app) == 0)
            #expect(try await Fixture.count("task_failures", on: app) == 0)
        }
    }

    /// The close refuses new outcomes with its own title, before and after the participant's stream records it.
    @Test(arguments: [false, true])
    func closedStudyRefusesPendingOutcomesAndReplaysAcceptedOnes(accepted: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, finite: true)
            let task = assignment.task
            let offline = try Offline(task)
            let session = try await Self.late(task) { _ in try await offline.confirm(on: app) }
            let receipt = accepted ? try await Self.late(task) { _ in try await offline.submit(session, on: app) } : nil
            try await StudyLifecycleFixture.apply(.closeDataCollection, study: assignment.study, researcher: researcher, on: app)
            try await Self.late(task) { now in
                for synchronized in [false, true] {
                    if synchronized {
                        _ = try await app.grove[ConsentService.self].taskPage(
                            enrollmentID: task.enrollmentId.requireId(), cursor: nil, limit: 100, now: now
                        )
                    }
                    if let receipt {
                        #expect(try await offline.submit(session, on: app) == receipt)
                    } else {
                        for refusal in [
                            await Self.problem { try await offline.confirm(on: app) },
                            await Self.problem { try await offline.submit(session, on: app) },
                            await Self.problem { try await Self.excuse(assignment, on: app) }
                        ] {
                            #expect(refusal?.status == .conflict && refusal?.title == "Data Collection Closed")
                        }
                    }
                }
            }
            #expect(try await Fixture.count("task_completions", on: app) == (accepted ? 1 : 0))
        }
    }

    @Test
    func withdrawalAfterTheEndStopsAtOnce() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, finite: true)
            let task = assignment.task
            let offline = try Offline(task)
            try await Self.late(task) { _ in
                let session = try await offline.confirm(on: app)
                _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: task.enrollmentId.requireId())
                for refusal in [
                    await Self.problem { try await offline.confirm(on: app) },
                    await Self.problem { try await offline.submit(session, on: app) },
                    await Self.problem { try await Self.excuse(assignment, on: app) }
                ] {
                    #expect(refusal?.status == .conflict && refusal?.detail == "The participant has withdrawn from the study")
                }
            }
            #expect(try await Fixture.count("task_completions", on: app) == 0)
        }
    }

    /// Each study decides about its own enrollment, so closing one leaves the same participant's answers for the other.
    @Test
    func closingOneStudyKeepsTheResponseOfAnotherEnrollment() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let closed = try await Fixture.assign(app: app, researcher: researcher, finite: true)
            let open = try await Fixture.assign(app: app, researcher: researcher, alongside: closed.study, finite: true)
            let refused = try Offline(closed.task)
            let kept = try Offline(open.task)
            try await StudyLifecycleFixture.apply(.closeDataCollection, study: closed.study, researcher: researcher, on: app)
            try await Self.late(open.task) { _ in
                #expect(await Self.problem { try await refused.confirm(on: app) }?.title == "Data Collection Closed")
                let session = try await kept.confirm(on: app)
                #expect(UUID(uuidString: session.consentId) == open.consent)
                _ = try await kept.submit(session, on: app)
            }
            #expect(try await Fixture.visible(open.task, on: app).state == .completed)
            #expect(try await Fixture.count("task_completions", on: app) == 1)
        }
    }

    /// Work missed at the end can be excused like work missed earlier, which then refuses its late response.
    @Test
    func missedWorkCanBeExcusedAfterTheEnd() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, finite: true)
            let task = assignment.task
            try await Self.late(task) { now in
                let item = try await Self.excuse(assignment, on: app)
                #expect(item.state == .cancelled && item.statusReason == .excused)
                let sql = try #require(app.db as? any SQLDatabase)
                let row = try #require(try await sql.raw("SELECT excused_at FROM task_excusals WHERE task_id = \(bind: task.id)").first())
                #expect(try row.decode(column: "excused_at", as: Date.self) == now)
                #expect(await Self.problem { try await Offline(task).confirm(on: app) }?.detail == "The task is no longer assigned")
            }
        }
    }
}


extension LateTaskResponseTests {
    /// Installs the finalization policy from the shipped installation SQL. The rest needs the isolated database roles.
    private static func installFinalizationPolicy(on sql: any SQLDatabase, clock: String = "pg_catalog.clock_timestamp()") async throws {
        let installation = try CreateTaskObservationFinalization.installationSQL()
        let start = try #require(installation.range(of: "CREATE FUNCTION public.trove_require_task_observation_policy_draft("))
        let end = try #require(installation.range(of: "\n$$;", range: start.upperBound..<installation.endIndex))
        // An installation with the finalization capability already has the function.
        let definition = installation[start.lowerBound..<end.upperBound]
            .replacing("CREATE FUNCTION", with: "CREATE OR REPLACE FUNCTION", maxReplacements: 1)
            .replacing("pg_catalog.clock_timestamp()", with: clock)
        try await sql.raw("\(unsafeRaw: String(definition))").run()
    }

    /// The drain's outcome when the policy refuses the receipt under this enrollment end, or nil when it admits the receipt.
    private static func policyOutcome(
        completion: UUID, enrollment: UUID, end: Date, on sql: any SQLDatabase
    ) async throws -> TaskObservationDrainCommand.Outcome? {
        try await sql.raw("UPDATE enrollments SET ends_at = \(bind: end) WHERE id = \(bind: enrollment)").run()
        do {
            _ = try await sql.raw("SELECT public.trove_require_task_observation_policy_draft(\(bind: completion))").all()
            return nil
        } catch let error as PSQLError {
            return TaskObservationDrainCommand.writeOutcome(for: error)
        }
    }

    /// The observation of a response accepted after the end can be finalized, also once the study closed.
    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "The finalization policy is PostgreSQL code"))
    func finalizationPolicyAdmitsResponsesAcceptedAfterTheEnd() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, finite: true)
            let task = assignment.task
            let sql = try #require(app.db as? any SQLDatabase)
            let (session, receipt) = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let session = try await Fixture.start(task, on: app)
                return (session, try await Fixture.complete(task.id, session: session, bytes: Fixture.response(for: session), on: app))
            }
            let completion = try receipt.id.requireId()
            let enrollment = try task.enrollmentId.requireId()
            try await sql.raw("""
                INSERT INTO task_observation_derivations (completion_id, task_id, enrollment_id)
                VALUES (\(bind: completion), \(bind: task.id), \(bind: enrollment)) ON CONFLICT DO NOTHING
                """)
                .run()
            try await Self.installFinalizationPolicy(on: sql)
            @Sendable
            func outcome(end: Date) async throws -> TaskObservationDrainCommand.Outcome? {
                try await Self.policyOutcome(completion: completion, enrollment: enrollment, end: end, on: sql)
            }
            // The database compares with its own clock, so the enrollment end moves before the acceptance.
            let end = session.startedAt.addingTimeInterval(receipt.acceptedAt.timeIntervalSince(session.startedAt) / 2)
            try #require(session.startedAt < end && end < receipt.acceptedAt)
            #expect(try await outcome(end: end) == nil)
            try await StudyLifecycleFixture.apply(.closeDataCollection, study: assignment.study, researcher: researcher, on: app)
            #expect(try await outcome(end: end) == nil)
            #expect(try await outcome(end: session.startedAt) == .refused)
            // The database clock trails the server that accepted the response.
            try await Self.installFinalizationPolicy(on: sql, clock: "pg_catalog.clock_timestamp() - interval '1 hour'")
            #expect(try await outcome(end: end) == .deferred)
            #expect(try await outcome(end: session.startedAt) == .refused)
            try await Self.installFinalizationPolicy(on: sql)
        }
    }
}
