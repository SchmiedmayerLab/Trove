// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import Testing
import TroveAPIServer
import VaporTesting


@testable import TroveServer


extension ParticipantTaskOutcomeTests {
    private typealias EnrollmentFixture = TaskCompletionFixture

    /// The end bounds the start of a session. A completion in flight across it is accepted.
    @Test(arguments: ["before", "during", "at"])
    func finiteWindowCutoff(moment: String) async throws {
        let storage = PublicationStorage()
        try await PublicationWorkflowFixtures.withApp(storageProvider: storage, validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await EnrollmentFixture.assign(app: app, researcher: researcher, finite: true)
            let end = try #require(assignment.task.cutoffAt)
            let enrollment = try await Enrollment.find(assignment.task.enrollmentId.requireId(), on: app.db)
            try #require(enrollment?.endsAt == end)
            let clock = MovableClock(moment == "at" ? end : end.addingTimeInterval(-60).flooredToSecond)
            try await TaskClock.$source.withValue({ clock.now }) {
                try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    let service = app.grove[ConsentService.self]
                    let english = try #require(LanguageTag(rawValue: "en-US"))
                    if moment == "at" {
                        await #expect {
                            try await service.startTaskSession(task: assignment.task.id, tag: "\"\(assignment.task.version)\"", language: english)
                        } throws: { ($0 as? TroveServer.ServerError)?.detail == "The task is outside its completion window" }
                        #expect(try await EnrollmentFixture.count("task_sessions", on: app) == 0)
                        return
                    }
                    let session = try await service.startTaskSession(task: assignment.task.id, tag: "\"\(assignment.task.version)\"", language: english)
                    let bytes = try EnrollmentFixture.response(for: session)
                    if moment == "during" { await storage.afterNextUpload { clock.move(to: end) } }
                    let receipt = try await EnrollmentFixture.complete(assignment.task.id, session: session, bytes: bytes, on: app)
                    #expect(receipt.acceptedAt == clock.now && receipt.performanceWindow.end == end)
                    #expect((receipt.acceptedAt >= end) == (moment == "during"))
                }
            }
        }
    }

    /// A window without an end has no deadline, so completion is accepted long after its start.
    @Test
    func windowWithoutAnEndAcceptsCompletionAtAnyLaterTime() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let assignment = try await EnrollmentFixture.assign(app: app, researcher: researcher)
            #expect(assignment.task.cutoffAt == nil)
            let later = Date().addingTimeInterval(400 * 86_400).flooredToSecond
            try await TaskClock.$source.withValue({ later }) {
                try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    let session = try await EnrollmentFixture.start(assignment.task, on: app)
                    #expect(session.performanceWindow.end == nil)
                    let bytes = try EnrollmentFixture.response(for: session)
                    let receipt = try await EnrollmentFixture.complete(assignment.task.id, session: session, bytes: bytes, on: app)
                    #expect(receipt.acceptedAt == later)
                    #expect(receipt.performanceWindow.end == nil)
                }
            }
        }
    }
}
