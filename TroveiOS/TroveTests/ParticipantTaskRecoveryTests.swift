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
        private(set) var sessionStarts = 0
        /// The cursor of each task request, empty for the first page of a series.
        private(set) var cursors: [String] = []
        private var expiredCursor: String?
        private var tasks: Components.Schemas.ParticipantTaskPage?

        init(enrollment: Trove.Enrollment, lookup: HTTPResponse.Status = .serviceUnavailable, title: String = "Unavailable") {
            self.enrollment = enrollment
            self.lookup = lookup
            self.title = title
        }

        func list(_ tasks: Components.Schemas.ParticipantTaskPage) { self.tasks = tasks }

        /// The first series continues at a cursor that the server answers with 410.
        func expire(_ cursor: String) { expiredCursor = cursor }

        private func taskPage(_ request: HTTPRequest) throws -> Components.Schemas.ParticipantTaskPage? {
            let query = URLComponents(string: request.path ?? "")?.queryItems
            let cursor = query?.first { $0.name == "cursor" }?.value ?? ""
            cursors.append(cursor)
            let page = try #require(tasks)
            guard let expiredCursor else {
                return page
            }
            guard cursor == expiredCursor else {
                return .init(snapshotVersion: 1, items: [], invalidated: [], nextCursor: expiredCursor)
            }
            self.expiredCursor = nil
            return nil
        }

        func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            switch operationID {
            case Operations.GetParticipantEnrollments.id:
                return (.init(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(try encoder.encode([enrollment])))
            case Operations.GetParticipantTasks.id:
                guard let page = try taskPage(request) else {
                    let problem = Components.Schemas.ProblemDetails(title: "Gone", status: 410)
                    return (.init(status: .gone, headerFields: [.contentType: "application/problem+json"]), HTTPBody(try encoder.encode(problem)))
                }
                return (.init(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(try encoder.encode(page)))
            case Operations.StartTaskSession.id:
                sessionStarts += 1
                let problem = Components.Schemas.ProblemDetails(title: "Unavailable", status: 503)
                return (
                    .init(status: .serviceUnavailable, headerFields: [.contentType: "application/problem+json"]),
                    HTTPBody(try encoder.encode(problem))
                )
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

    /// An update can add a member the saved file lacks. The file still names its study and is replaced by a refresh.
    @Test
    func anUnreadableTaskFileKeepsItsStudyAndDoesNotBlockTheOthers() async throws {
        try await Self.withFixture(http: { HTTP(enrollment: $0) }, operation: { fixture in
            let other = UUID()
            let damaged = UUID()
            try await fixture.api.withParticipantJournal(for: fixture.session) { _, scope, root in
                let directory = try HealthDataStorage.directory(for: scope, root: root)
                let study = ["study": UUID().uuidString, "enrollment": other.uuidString, "title": "Other"]
                try JSONSerialization.data(withJSONObject: ["version": 4, "items": [["id": "unknown"]], "study": study])
                    .write(to: directory.appending(path: "tasks-\(other.uuidString.lowercased()).json"))
                try Data("{".utf8).write(to: directory.appending(path: "tasks-\(damaged.uuidString.lowercased()).json"))
            }
            let saved = try await fixture.api.savedTaskStudies(for: fixture.session)
            #expect(Set(saved.map(\.enrollment)) == [fixture.enrollment, other])
            let cached = try await fixture.api.cachedParticipantTasks(enrollment: other, for: fixture.session)
            #expect(cached?.version == 0 && cached?.items.isEmpty == true)
            #expect(try await fixture.api.cachedParticipantTasks(enrollment: damaged, for: fixture.session)?.version == nil)
        })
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

    /// An excused task accepts no response anymore, so its answers leave the device once the server holds no receipt.
    @Test(arguments: [false, true])
    func missingReceiptOfAClosedTaskRemovesTheAnswers(lookupFails: Bool) async throws {
        try await Self.withFixture(http: { enrollment in
            lookupFails ? HTTP(enrollment: enrollment) : HTTP(enrollment: enrollment, lookup: .notFound, title: "Task Receipt Not Found")
        }, operation: { fixture in
            let cached = try await fixture.api.cachedParticipantTasks(enrollment: fixture.enrollment, for: fixture.session)
            var task = try #require(cached?.items.first)
            task.state = .cancelled
            await fixture.http.list(.init(snapshotVersion: 2, items: [task], invalidated: [], checkpoint: UUID().uuidString.lowercased()))
            try await fixture.api.recoverParticipantTasks(for: fixture.session)
            #expect(await fixture.http.lookups == 1)
            #expect(try await fixture.retainsAnswers() == lookupFails)
            let isNotSent = try await fixture.status() == .notSent
            #expect(isNotSent != lookupFails)
        })
    }
}


extension ParticipantTaskRecoveryTests {
    /// The server no longer continues the series of pages, so the app reads all tasks again from the first page.
    @Test
    func anExpiredCursorLeadsToOneFullRefreshThatKeepsTheAnswers() async throws {
        try await Self.withFixture(http: { HTTP(enrollment: $0) }, operation: { fixture in
            let saved = try await fixture.status()
            let study = try #require(try await fixture.api.savedTaskStudies(for: fixture.session).first)
            let cached = try await fixture.api.cachedParticipantTasks(enrollment: fixture.enrollment, for: fixture.session)
            let task = try #require(cached?.items.first)
            let cursor = UUID().uuidString.lowercased()
            await fixture.http.list(.init(snapshotVersion: 2, items: [task], invalidated: [], checkpoint: UUID().uuidString.lowercased()))
            await fixture.http.expire(cursor)
            try await fixture.api.refreshParticipantTasks(study: study, for: fixture.session)
            #expect(await fixture.http.cursors == ["", cursor, ""])
            let refreshed = try await fixture.api.cachedParticipantTasks(enrollment: fixture.enrollment, for: fixture.session)
            #expect(refreshed?.version == 2 && refreshed?.items == [task])
            #expect(try await fixture.retainsAnswers())
            let status = try await fixture.status()
            #expect(saved != nil && status == saved)
        })
    }

    /// Accepting a revision removes the open tasks of the earlier one. A response already saved for such a task stays
    /// unchanged and is sent once a refresh has read the tasks of the new revision.
    @Test
    func acceptingARevisionKeepsAPendingResponse() async throws {
        try await Self.withFixture(http: { HTTP(enrollment: $0) }, operation: { fixture in
            guard case .pending(let command) = try await fixture.status() else {
                Issue.record("The saved response is not pending")
                return
            }
            let study = try #require(try await fixture.api.savedTaskStudies(for: fixture.session).first)
            let initial = try await fixture.api.cachedParticipantTasks(enrollment: fixture.enrollment, for: fixture.session)
            var replacement = try #require(initial?.items.first)
            replacement.id = String(repeating: "d", count: 64)
            replacement.revision = 2
            let receipt = Components.Schemas.ConsentRecordResponse(
                id: UUID().uuidString.lowercased(),
                enrollmentId: fixture.enrollment.uuidString.lowercased(),
                revision: 2,
                userResponses: .init(),
                createdAt: Self.now.addingTimeInterval(30)
            )
            try await fixture.api.withParticipantJournal(for: fixture.session) { _, scope, root in
                try fixture.api.invalidateTaskSnapshot(study: study, after: receipt, scope: scope, root: root)
            }
            let adopted = try await fixture.api.cachedParticipantTasks(enrollment: fixture.enrollment, for: fixture.session)
            #expect(adopted?.items.map(\.id) == [fixture.task] && adopted?.items.first?.state == .cancelled)
            #expect(try await fixture.status() == .pending(command))
            await #expect(throws: (any Error).self) {
                try await fixture.api.sendParticipantOutcome(command, study: study.study, for: fixture.session, automatically: true)
            }
            #expect(await fixture.http.sessionStarts == 0)

            await fixture.http.list(.init(snapshotVersion: 2, items: [replacement], invalidated: [], checkpoint: UUID().uuidString.lowercased()))
            try await fixture.api.recoverParticipantTasks(for: fixture.session)
            #expect(await fixture.http.sessionStarts == 1)
            #expect(try await fixture.status() == .pending(command))
            let current = try await fixture.api.cachedParticipantTasks(enrollment: fixture.enrollment, for: fixture.session)
            #expect(Set(current?.items.map(\.id) ?? []) == [fixture.task, replacement.id])
        })
    }
}
