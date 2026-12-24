//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
@testable import Trove
import TroveAPIClient
import UserNotifications


@MainActor
private final class SilentCenter: ParticipantTaskReminders.NotificationCenter {
    func authorizationStatus() async -> UNAuthorizationStatus { .denied }
    func requestAuthorization() async throws -> Bool { false }
    func pendingRequests() async -> [ParticipantTaskReminders.PendingRequest] { [] }
    func deliveredIdentifiers() async -> [String] { [] }
    func removePending(_ identifiers: [String]) {}
    func removeDelivered(_ identifiers: [String]) {}
    func add(_ reminder: ParticipantTaskReminders.Reminder) async throws {}
}


/// Foreground recovery of a saved response whose enrollment no longer accepts it.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ParticipantTaskRecoveryTests {
    private actor HTTP: ClientTransport {
        let enrollment: Trove.Enrollment
        let lookup: HTTPResponse.Status
        let title: String
        private(set) var lookups = 0

        init(enrollment: Trove.Enrollment, lookup: HTTPResponse.Status = .serviceUnavailable, title: String = "Unavailable") {
            self.enrollment = enrollment
            self.lookup = lookup
            self.title = title
        }

        func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            switch operationID {
            case Operations.GetParticipantEnrollments.id:
                return (.init(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(try encoder.encode([enrollment])))
            case Operations.GetParticipantTaskReceipt.id:
                lookups += 1
                let problem = Components.Schemas.ProblemDetails(title: title, status: lookup.code)
                return (.init(status: lookup, headerFields: [.contentType: "application/problem+json"]), HTTPBody(try encoder.encode(problem)))
            default:
                Issue.record("Recovery sent an unexpected request: \(operationID)")
                throw URLError(.unsupportedURL)
            }
        }
    }

    private struct Fixture {
        let api: TroveAPIModule
        let session: KeycloakSessionSnapshot
        let http: HTTP
        let enrollment: UUID
        let task: String

        @MainActor
        func status() async throws -> TaskOutcomeStatus? {
            try await api.withParticipantJournal(for: session) { journal, scope, _ in
                try await journal.taskOutcomeStatus(id: task, enrollment: enrollment, expectedScope: scope)
            }
        }

        @MainActor
        func retainsAnswers() async throws -> Bool {
            try await api.withParticipantJournal(for: session) { journal, scope, _ in
                try await journal.retainsUnacceptedTaskOutcomes(enrollment: enrollment, expectedScope: scope)
            }
        }
    }

    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let response = Data("""
        {"resourceType":"QuestionnaireResponse","authored":"2027-01-15T08:00:30Z",
         "subject":{"type":"Patient","identifier":{"system":"https://study.example.test","value":"synthetic"}}}
        """.utf8)

    private static func withFixture(
        http: (Trove.Enrollment) -> HTTP, operation: (Fixture) async throws -> Void
    ) async throws {
        let root = URL.temporaryDirectory.appending(path: "trove-task-recovery-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let lifecycle = KeycloakSessionLifecycle()
        let issuer = try #require(URL(string: "https://identity.example.test/realm"))
        try lifecycle.install(subject: "participant", issuer: issuer, for: lifecycle.generation)
        let session = try #require(lifecycle.snapshot)
        let study = TroveAPIModule.SavedTaskStudy(study: UUID(), enrollment: UUID(), title: "Study")
        let transport = http(.init(
            id: study.enrollment.uuidString.lowercased(),
            studyId: study.study.uuidString.lowercased(),
            participantId: session.subject,
            currentRevision: 1,
            stateVersion: 1,
            enrolledAt: now,
            studyExecution: .active
        ))
        let api = TroveAPIModule(
            sessionLifecycle: lifecycle,
            applicationSupport: root,
            reminders: ParticipantTaskReminders(center: SilentCenter(), now: { now }),
            transport: transport
        )
        api.configure()
        let task = try await saveResponse(for: study, in: api, session: session)
        try await operation(.init(api: api, session: session, http: transport, enrollment: study.enrollment, task: task))
    }

    /// Leaves one completed response and its task snapshot on the device, as an offline completion does.
    private static func saveResponse(
        for study: TroveAPIModule.SavedTaskStudy, in api: TroveAPIModule, session: KeycloakSessionSnapshot
    ) async throws -> String {
        let enrollment = study.enrollment.uuidString.lowercased()
        let task = Components.Schemas.ParticipantTaskOccurrence(
            id: String(repeating: "a", count: 64),
            enrollmentId: enrollment,
            publicationId: UUID().uuidString,
            revision: 1,
            artifactId: UUID().uuidString,
            bundleSha256: String(repeating: "b", count: 64),
            componentId: UUID().uuidString,
            scheduleId: UUID().uuidString,
            sha256: String(repeating: "c", count: 64),
            questionnaireCanonical: "https://study.example.test/Questionnaire/first|1",
            language: "en",
            administrationLanguages: ["en"],
            opensAt: now,
            dueAt: now.addingTimeInterval(60),
            cutoffAt: now.addingTimeInterval(120),
            timeZone: "UTC",
            notification: false,
            state: .assigned,
            version: 1,
            assignedAt: now,
            resultReferences: []
        )
        let language = try #require(LanguageTag(rawValue: "en"))
        try await api.withParticipantJournal(for: session) { journal, scope, root in
            let file = try HealthDataStorage.directory(for: scope, root: root).appending(path: "tasks-\(enrollment).json")
            try JSONEncoder().encode(TroveAPIModule.ParticipantTaskSnapshot(version: 1, items: [task], study: study)).write(to: file)
            let started = try await journal.beginOfflineTaskSession(
                for: task, language: language, at: now.addingTimeInterval(1), expectedScope: scope
            )
            _ = try await journal.stageTaskOutcome(
                .completion(response: Self.response), for: started, idempotencyKey: UUID(), expectedScope: scope
            )
        }
        return task.id
    }

    @Test
    func confirmedWithdrawalRemovesTheAnswersWithoutClaimingTheyWereNotSent() async throws {
        try await Self.withFixture(http: { enrollment in
            var enrollment = enrollment
            enrollment.withdrawnAt = Self.now
            return HTTP(enrollment: enrollment)
        }, operation: { fixture in
            try await fixture.api.recoverParticipantTasks(for: fixture.session)
            #expect(try await fixture.status() == .unconfirmed)
            #expect(try await !fixture.retainsAnswers())
            #expect(await fixture.http.lookups == 0)
            let listed = try await fixture.api.unsentParticipantTasks(enrollment: fixture.enrollment, for: fixture.session)
            #expect(listed.map(\.id) == [fixture.task])
        })
    }

    @Test
    func failingLookupKeepsTheAnswersAndIsRepeatedOncePerPass() async throws {
        try await Self.withFixture(http: { enrollment in
            var enrollment = enrollment
            enrollment.studyExecution = .closed
            return HTTP(enrollment: enrollment)
        }, operation: { fixture in
            for pass in 1...2 {
                try await fixture.api.recoverParticipantTasks(for: fixture.session)
                #expect(await fixture.http.lookups == pass)
                #expect(try await fixture.status() == .unconfirmed)
                #expect(try await fixture.retainsAnswers())
            }
        })
    }

    @Test
    func missingReceiptOfAClosedStudyRemovesTheAnswers() async throws {
        try await Self.withFixture(http: { enrollment in
            var enrollment = enrollment
            enrollment.studyExecution = .closed
            return HTTP(enrollment: enrollment, lookup: .notFound, title: "Task Receipt Not Found")
        }, operation: { fixture in
            for _ in 1...2 {
                try await fixture.api.recoverParticipantTasks(for: fixture.session)
                #expect(try await fixture.status() == .notSent)
                #expect(try await !fixture.retainsAnswers())
            }
            #expect(await fixture.http.lookups == 1)
        })
    }
}
