// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


/// Sessions the device starts offline, confirmed at the next sync, and responses uploaded after the cutoff.
struct ParticipantTaskOfflineSessionTests {
    private typealias Fixture = TaskCompletionFixture

    /// The detail of the refusal `body` throws, or nil when it succeeds.
    private static func detail(_ body: () async throws -> some Any) async -> String? {
        do {
            _ = try await body()
            return nil
        } catch {
            return (error as? ServerError)?.detail
        }
    }

    private static func confirm(
        _ task: TaskOccurrenceStore.Item, session: UUID, startedAt: Date, on app: Application
    ) async throws -> Components.Schemas.TaskSession {
        try await app.grove[ConsentService.self].startTaskSession(
            task: task.id, tag: "\"\(task.version)\"", session: session, language: #require(LanguageTag(rawValue: "en-US")), startedAt: startedAt
        )
    }

    /// The detail of the refusal of a session confirmed when server time is `now`.
    private static func refusal(
        of task: TaskOccurrenceStore.Item, session: UUID, startedAt: Date, at now: Date, on app: Application
    ) async -> String? {
        await TaskClock.$now.withValue({ now }) {
            await detail { try await confirm(task, session: session, startedAt: startedAt, on: app) }
        }
    }

    private static func expectRefusedStarts(_ task: TaskOccurrenceStore.Item, at starts: [Date], on app: Application) async throws {
        let english = try #require(LanguageTag(rawValue: "en-US"))
        for start in starts {
            #expect(await Fixture.refuses(.conflict) {
                try await app.grove[ConsentService.self].startTaskSession(
                    task: task.id, tag: "\"\(task.version)\"", session: UUID(), language: english, startedAt: start
                )
            })
        }
    }

    private static func expectSupersededAfterCompletion(
        _ task: TaskOccurrenceStore.Item, session: Components.Schemas.TaskSession, now: Date, on app: Application
    ) async throws {
        let bytes = try Fixture.response(for: session, authored: StudyPointExport.timestamp(session.startedAt))
        _ = try await Fixture.complete(task.id, session: session, bytes: bytes, on: app)
        let english = try #require(LanguageTag(rawValue: "en-US"))
        let late = await Fixture.attempt {
            try await app.grove[ConsentService.self].startTaskSession(
                task: task.id, tag: "\"\(task.version)\"", session: UUID(), language: english, startedAt: now
            )
        }
        if case .failure(let error) = late {
            #expect((error as? ServerError)?.title == "Task Session Superseded")
        } else {
            Issue.record("A second session was confirmed after the completion")
        }
    }

    private static func checkConfirmedSessionOutcome(
        _ session: Components.Schemas.TaskSession, tag: String, reportFailure: Bool, on app: Application
    ) async throws {
        let service = app.grove[ConsentService.self]
        let task = session.taskId
        let id = try session.id.requireId()
        let outcomeAt = session.startedAt.addingTimeInterval(1)
        let command = UUID()
        try await TaskClock.$now.withValue({ outcomeAt }) {
            let replay = try await service.startTaskSession(
                task: task, tag: tag, session: id, language: session.language, startedAt: session.startedAt
            )
            #expect(replay == session)
            #expect(await Self.detail {
                if reportFailure {
                    _ = try await service.failTask(task: task, session: id, command: command, failedAt: outcomeAt)
                } else {
                    let bytes = try Fixture.response(for: session)
                    _ = try await Fixture.complete(task, session: session, bytes: bytes, on: app, command: command)
                }
            } == "The session consent was not in force at its start")
            let unchanged = try await service.startTaskSession(
                task: task, tag: tag, session: id, language: session.language, startedAt: session.startedAt
            )
            #expect(unchanged == session)
        }
    }

    /// A session and response made within the window while offline are accepted at a sync after the cutoff. A response
    /// authored after the cutoff, a start after the cutoff and a start ahead of server time are refused.
    @Test
    func offlineSessionAndResponseAreAcceptedAfterTheCutoff() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let task = try await ParticipantTaskOutcomeTests.sameDayOccurrence(
                like: assignment.task, day: DateComponents(year: 2027, month: 6, day: 15), on: app
            )
            let cutoff = try #require(task.cutoffAt)
            let service = app.grove[ConsentService.self]
            let english = try #require(LanguageTag(rawValue: "en-US"))
            let tag = "\"\(task.version)\""
            let started = cutoff.addingTimeInterval(-600)
            let sync = cutoff.addingTimeInterval(3 * 86_400)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await TaskClock.$now.withValue({ sync }) {
                    try await Self.expectRefusedStarts(task, at: [cutoff, sync.addingTimeInterval(TaskResultEvidence.clockTolerance + 1)], on: app)
                    let id = UUID()
                    let session = try await service.startTaskSession(task: task.id, tag: tag, session: id, language: english, startedAt: started)
                    #expect(session.id == id.uuidString.lowercased() && session.startedAt == started)
                    let replay = try await service.startTaskSession(task: task.id, tag: tag, session: id, language: english, startedAt: started)
                    #expect(replay == session)
                    #expect(await Self.detail {
                        try await service.startTaskSession(
                            task: assignment.task.id, tag: "\"\(assignment.task.version)\"", session: id, language: english, startedAt: sync
                        )
                    } == "The session ID is already in use")
                    let late = try Fixture.response(for: session, authored: StudyPointExport.timestamp(cutoff))
                    #expect(await Fixture.refuses(.unprocessableContent) {
                        try await Fixture.complete(task.id, session: session, bytes: late, on: app)
                    })
                    let authored = cutoff.addingTimeInterval(-60)
                    let bytes = try Fixture.response(for: session, authored: StudyPointExport.timestamp(authored))
                    let receipt = try await Fixture.complete(task.id, session: session, bytes: bytes, on: app)
                    #expect(receipt.acceptedAt == sync && receipt.authored == StudyPointExport.timestamp(authored))
                }
            }
        }
    }

    /// Two devices start the same occurrence offline. The first confirmed session wins; the other device's session and
    /// response are refused as superseded.
    @Test
    func firstConfirmedSessionWinsAndTheOtherIsSuperseded() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let task = assignment.task
            let owner = try await Fixture.token()
            let first = try await Fixture.startHTTPSession(task, owner: owner, language: "en-US", on: app)
            let second = try await app.sendRequest(.POST, "\(apiBasePath)/participant/tasks/\(task.id)/session") { request in
                request.bearerAuth(owner)
                request.headers.replaceOrAdd(name: "If-Match", value: "\"\(task.version)\"")
                try request.encodeJSONBody(["id": UUID().uuidString, "language": "en-US", "startedAt": first.startedAt.ISO8601Format()])
            }
            #expect(second.status == .conflict && second.body.string.contains("Task Session Superseded"))
            var other = first
            other.id = UUID().uuidString.lowercased()
            let response = try await Fixture.completeHTTP(
                task.id, session: other, bytes: Fixture.response(for: first), bearer: owner, command: UUID(), on: app
            )
            #expect(response.status == .conflict && response.body.string.contains("Task Session Superseded"))
            #expect(try await Fixture.count("task_sessions", on: app) == 1)
            #expect(try await Fixture.count("task_completions", on: app) == 0)
            let accepted = try await Fixture.completeHTTP(
                task.id, session: first, bytes: Fixture.response(for: first), bearer: owner, command: UUID(), on: app
            )
            #expect(accepted.status == .ok)
        }
    }

    @Test(arguments: [false, true])
    func skewedSessionReplayKeepsOriginalConsentButNewOutcomeRequiresConsentAtStart(reportFailure: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, sameDay: true)
            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            let task = assignment.task
            let service = app.grove[ConsentService.self]
            let enrollment = try task.enrollmentId.requireId()
            let language = try #require(LanguageTag(rawValue: "en-US"))
            let id = UUID()
            let tag = "\"\(task.version)\""
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let confirmation = try TaskOccurrenceStore.microseconds(TaskClock.now())
                let startedAt = confirmation.addingTimeInterval(TaskResultEvidence.clockTolerance - 1)
                // This replica's clock runs ahead of the one that records the adoption.
                let session = try await TaskClock.$now.withValue({ startedAt.addingTimeInterval(1) }) {
                    try await service.startTaskSession(task: task.id, tag: tag, session: id, language: language, startedAt: startedAt)
                }
                #expect(UUID(uuidString: session.consentId) == assignment.consent)
                await TaskClock.$now.withValue({ confirmation }) {
                    #expect(await Self.detail {
                        try await service.failTask(task: task.id, session: id, command: UUID(), failedAt: startedAt.flooredToSecond)
                    } == "Retry when the recorded session start has passed")
                }
                let adoption = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: enrollment, on: app, revision: task.revision + 1)
                let adoptedAt = try #require(adoption.createdAt)
                try #require(confirmation < adoptedAt && adoptedAt < session.startedAt)

                try await Self.checkConfirmedSessionOutcome(session, tag: tag, reportFailure: reportFailure, on: app)
                #expect(try await Fixture.count("task_sessions", on: app) == 1)
                #expect(try await Fixture.count("task_failures", on: app) == 0)
                #expect(try await Fixture.count("task_completions", on: app) == 0)
            }
        }
    }

    /// A device clock 200 seconds ahead records a start that a revision adopted in the meantime precedes. The session
    /// must not take the replaced consent, because no outcome could then be accepted for it.
    @Test
    func futureStartWaitsAndDoesNotTakeAConsentReplacedInBetween() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, sameDay: true)
            try await Fixture.publish(studyID: assignment.study, app: app, researcher: researcher)
            let task = assignment.task
            let id = UUID()
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let now = try TaskOccurrenceStore.microseconds(TaskClock.now())
                let startedAt = now.addingTimeInterval(200)
                let early = await Self.refusal(of: task, session: id, startedAt: startedAt, at: now, on: app)
                #expect(early == "Retry when the recorded session start has passed")
                let adoption = try await ClinicalEventStoreTests.acceptConsent(
                    enrollmentID: task.enrollmentId.requireId(), on: app, revision: task.revision + 1
                )
                let adoptedAt = try #require(adoption.createdAt)
                try #require(now < adoptedAt && adoptedAt < startedAt)
                let reached = await Self.refusal(of: task, session: id, startedAt: startedAt, at: startedAt.addingTimeInterval(1), on: app)
                #expect(reached == "The adopted task revision changed")
                #expect(try await Fixture.count("task_sessions", on: app) == 0)
            }
        }
    }

    /// A first start can use the device time tolerance. Replays must match the exact start and language. A device that
    /// confirms after another device completed receives the superseded reason.
    @Test
    func deviceTimesAreBoundedAndReplaysMustMatch() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let task = assignment.task
            #expect(task.cutoffAt == nil)
            let service = app.grove[ConsentService.self]
            let english = try #require(LanguageTag(rawValue: "en-US"))
            let german = try #require(LanguageTag(rawValue: "de"))
            let tag = "\"\(task.version)\""
            // An outcome's recorded time is compared with the exact clock value. A microsecond `Date` can lie just below its
            // decimal value, so an outcome at a fractional clock would not yet have passed. A whole second is exact.
            let now = TaskClock.now().addingTimeInterval(5).flooredToSecond
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await TaskClock.$now.withValue({ now }) {
                    let ahead = now.addingTimeInterval(TaskResultEvidence.clockTolerance + 1)
                    let skewed = await Fixture.attempt {
                        try await service.startTaskSession(task: task.id, tag: tag, session: UUID(), language: english, startedAt: ahead)
                    }
                    #expect((try? skewed.get()) == nil)
                    if case .failure(let error) = skewed {
                        #expect((error as? ServerError)?.detail == "The device time lies too far after server time")
                    }
                    let id = UUID()
                    let start = now
                    let session = try await service.startTaskSession(task: task.id, tag: tag, session: id, language: english, startedAt: start)
                    for (language, replayed) in [(german, start), (english, start.addingTimeInterval(1))] {
                        #expect(await Self.detail {
                            try await service.startTaskSession(task: task.id, tag: tag, session: id, language: language, startedAt: replayed)
                        } == "The session language or start changed")
                    }
                    #expect(await Self.detail {
                        try await service.failTask(task: task.id, session: id, command: UUID(), failedAt: now.addingTimeInterval(-1))
                    } == "The failure precedes the session start")
                    #expect(await Self.detail {
                        try await service.failTask(task: task.id, session: id, command: UUID(), failedAt: ahead)
                    } == "The device time lies too far after server time")
                    try await Self.expectSupersededAfterCompletion(task, session: session, now: now, on: app)
                }
            }
        }
    }
}


extension ParticipantTaskOfflineSessionTests {
    @Test
    func firstConfirmationWhoseEnrollmentEndsBeforeAdmissionIsRefused() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher, finite: true)
            let task = assignment.task
            let end = try #require(task.cutoffAt)
            let before = end.addingTimeInterval(-60)
            let service = app.grove[ConsentService.self]
            let language = try #require(LanguageTag(rawValue: "en-US"))
            let session = UUID()
            let auditCount = try await Fixture.count("audit_events", on: app)
            // The lock and evidence checks see an open enrollment. Admission sees the exclusive end.
            let clock = AdvancingTaskClock(before: before, after: end, earlierReads: 2)
            await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                await TaskClock.$now.withValue({ clock.read() }) {
                    await #expect {
                        try await service.startTaskSession(
                            task: task.id, tag: "\"\(task.version)\"", session: session, language: language, startedAt: before
                        )
                    } throws: { ($0 as? TroveServer.ServerError)?.detail == "The enrollment is closed" }
                }
            }
            #expect(try await Fixture.count("task_sessions", on: app) == 0)
            #expect(try await Fixture.count("audit_events", on: app) == auditCount)
        }
    }

    @Test(arguments: [false, true])
    func maximumSkewOutcomeCanBeRetriedAfterStartWithUnchangedConsent(reportFailure: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await Fixture.assign(app: app, researcher: researcher)
            let task = assignment.task
            let service = app.grove[ConsentService.self]
            let id = UUID()
            let command = UUID()
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let confirmation = TaskClock.now().addingTimeInterval(5).flooredToSecond
                let start = confirmation.addingTimeInterval(TaskResultEvidence.clockTolerance)
                let early = await Self.refusal(of: task, session: id, startedAt: start, at: confirmation, on: app)
                #expect(early == "Retry when the recorded session start has passed")
                let session = try await TaskClock.$now.withValue({ start }) { try await Self.confirm(task, session: id, startedAt: start, on: app) }
                #expect(UUID(uuidString: session.consentId) == assignment.consent)
                let bytes = try Fixture.response(for: session, authored: StudyPointExport.timestamp(start))
                let submit: @Sendable () async throws -> String = {
                    if reportFailure {
                        return try await service.failTask(task: task.id, session: id, command: command, failedAt: start).id
                    }
                    return try await Fixture.complete(task.id, session: session, bytes: bytes, on: app, command: command).id
                }
                await TaskClock.$now.withValue({ start.addingTimeInterval(-1) }) {
                    #expect(await Self.detail { try await submit() } == "Retry when the recorded session start has passed")
                }
                let table = reportFailure ? "task_failures" : "task_completions"
                #expect(try await Fixture.count(table, on: app) == 0)
                try await TaskClock.$now.withValue({ start.addingTimeInterval(1) }) {
                    #expect(try await Self.confirm(task, session: id, startedAt: start, on: app) == session)
                    let receipt = try await submit()
                    #expect(try await submit() == receipt)
                }
                #expect(try await Fixture.count(table, on: app) == 1)
            }
        }
    }
}
