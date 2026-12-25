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
@testable import TroveAPIClient
import TroveAPITypes


/// A consent for a new revision and the sessions of the revision before it.
struct OfflineTaskConsentTests {
    private struct Refusal: ClientTransport {
        let status: Int
        var title = "Conflict"

        func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
            #expect(operationID == "startTaskSession")
            let problem = Components.Schemas.ProblemDetails(title: title, status: status)
            let body = HTTPBody(try JSONEncoder().encode(problem))
            return (.init(status: .init(code: status), headerFields: [.contentType: "application/problem+json"]), body)
        }
    }

    private static let scope = DeliveryFixture.scope
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test
    func pendingConsentStopsOnlyNewSessionsOfItsEnrollment() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let enrollment = UUID(), other = UUID()
            let started = try await Self.begin("a", enrollment: enrollment, in: journal)
            let command = Self.consent(enrollment)
            try await journal.stageConsent(command, expectedScope: Self.scope)
            await #expect(throws: DeliveryJournalError.consentPending) {
                try await Self.begin("b", enrollment: enrollment, in: journal)
            }
            #expect(try await !journal.startedTaskSession(
                id: String(repeating: "b", count: 64), enrollment: enrollment, expectedScope: Self.scope
            ))
            let resumed = try await Self.begin("a", enrollment: enrollment, in: journal)
            #expect(resumed == started)
            _ = try await Self.begin("c", enrollment: other, in: journal)
            try await journal.clearPendingConsent(
                enrollment: enrollment, commandID: command.evidence.commandID, expectedScope: Self.scope
            )
            _ = try await Self.begin("b", enrollment: enrollment, in: journal)
        }
    }

    /// The device clock is 90 seconds ahead of the server.
    @Test
    func consentWaitsWhileTheServerHasNotReachedAStart() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let enrollment = UUID()
            _ = try await Self.begin("a", enrollment: enrollment, in: journal)
            let soon = try await Self.delay(enrollment, in: journal, answer: .init(status: 409), at: 10)
            #expect(soon == 15)
            let unavailable = try await Self.delay(enrollment, in: journal, answer: .init(status: 503), at: 295)
            #expect(unavailable == 5)
            // The server refuses a start further ahead, so an older session cannot be waiting for its clock.
            let old = try await Self.delay(enrollment, in: journal, answer: .init(status: 409), at: 301)
            #expect(old == nil)
            let otherEnrollment = try await Self.delay(UUID(), in: journal, answer: .init(status: 409), at: 10)
            #expect(otherEnrollment == nil)
        }
    }

    @Test
    func aConfirmedSessionIsNotConfirmedAgain() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let enrollment = UUID()
            let session = try await Self.begin("a", enrollment: enrollment, in: journal)
            let command = try await journal.stageTaskOutcome(
                .failure(failedAt: session.startedAt), for: session, idempotencyKey: UUID(), expectedScope: Self.scope
            )
            let queued = try await Self.delay(enrollment, in: journal, answer: .init(status: 409), at: 10)
            #expect(queued == 15)
            let confirmation = Components.Schemas.TaskSession(
                id: session.id.uuidString,
                taskId: session.assignment.id,
                consentId: UUID().uuidString,
                language: session.language,
                startedAt: session.startedAt,
                performanceWindow: .init(start: session.assignment.opensAt, end: session.assignment.cutoffAt),
                subjectIdentifier: .init(system: "https://study.example.test", value: "synthetic")
            )
            _ = try await journal.prepareTaskOutcome(command, expectedScope: Self.scope, confirmed: confirmation)
            let confirmed = try await Self.delay(enrollment, in: journal, answer: .init(status: 409), at: 10)
            #expect(confirmed == nil)
        }
    }

    @Test(arguments: [
        (400, "Bad Request"), (403, "Forbidden"), (404, "Not Found"), (409, "Task Session Superseded"), (409, "Data Collection Closed")
    ])
    func sessionRefusedForGoodHoldsNothingBack(status: Int, title: String) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let enrollment = UUID()
            _ = try await Self.begin("a", enrollment: enrollment, in: journal)
            let delay = try await Self.delay(enrollment, in: journal, answer: .init(status: status, title: title), at: 10)
            #expect(delay == nil)
        }
    }
}


extension OfflineTaskConsentTests {
    private static func delay(
        _ enrollment: UUID, in journal: EventDeliveryJournal, answer: Refusal, at offset: TimeInterval
    ) async throws -> TimeInterval? {
        let client = Client(serverURL: try #require(URL(string: "https://trove.test")), configuration: .trove, transport: answer)
        return try await OfflineTaskTransport(client: client, scope: scope) { _ in }
            .startedTaskDelay(enrollment: enrollment, study: UUID(), from: journal, at: now.addingTimeInterval(offset))
    }

    @discardableResult
    private static func begin(_ task: String, enrollment: UUID, in journal: EventDeliveryJournal) async throws -> OfflineTaskSession {
        var assignment = OfflineTaskSessionTests.assignment(enrollment: enrollment, at: now)
        assignment.id = String(repeating: task, count: 64)
        return try await journal.beginOfflineTaskSession(
            for: assignment, language: #require(LanguageTag(rawValue: "en")), at: now, expectedScope: scope
        )
    }

    private static func consent(_ enrollment: UUID) -> PendingConsentCommand {
        .init(evidence: .init(
            enrollmentID: enrollment,
            commandID: UUID(),
            studyID: UUID(),
            studyTitle: "Synthetic study",
            reviewedRevision: 2,
            reviewedBundleSHA256: String(repeating: "a", count: 64),
            clientCapabilities: .init(definitionSchemaVersions: ["schema"], executionCapabilities: ["first"]),
            presentation: .init(presentationId: UUID().uuidString, locale: "en-US", digest: String(repeating: "b", count: 64)),
            enrollmentETag: "\"enrollment-\(enrollment.uuidString)-v1\"",
            expectedEnrollmentVersion: 1,
            responses: .init(selects: .init(additionalProperties: [:]))
        ), pdf: Data([1]))
    }
}
