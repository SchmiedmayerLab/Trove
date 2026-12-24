// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import HTTPTypes
@_spi(Generated) import OpenAPIRuntime
import Testing
@testable import TroveAPIClient
import TroveAPITypes


extension OfflineTaskSessionTests {
    private struct Outcome {
        let payload: TaskOutcomeCommand.Payload
        let receipt: TaskOutcomeCommand.Receipt
        let encodedReceipt: Data
    }

    private struct OutcomeFixture {
        let study: UUID
        let command: TaskOutcomeCommand
        let receipt: TaskOutcomeCommand.Receipt
        let transport: OfflineTaskTransport
    }

    enum CompletionRejection: Sendable {
        case supersededOnConfirmation
        case supersededOnOutcome
        case futureStart
        case unavailable
        case collectionClosed
        case collectionClosedAfterAcceptance

        var isSuperseded: Bool { self == .supersededOnConfirmation || self == .supersededOnOutcome }

        var status: HTTPResponse.Status { self == .unavailable ? .serviceUnavailable : .conflict }

        func response() throws -> (HTTPResponse, HTTPBody?) {
            let title: String
            switch self {
            case .supersededOnConfirmation, .supersededOnOutcome:
                title = "Task Session Superseded"
            case .futureStart:
                title = "Conflict"
            case .unavailable:
                title = "Service Unavailable"
            case .collectionClosed, .collectionClosedAfterAcceptance:
                title = "Data Collection Closed"
            }
            let detail = self == .futureStart ? "Retry when the recorded session start has passed" : nil
            let problem = Components.Schemas.ProblemDetails(title: title, status: status.code, detail: detail)
            let body = HTTPBody(try JSONEncoder().encode(problem))
            return (.init(status: status, headerFields: [.contentType: "application/problem+json"]), body)
        }
    }

    /// How a receipt lookup is refused, by the server or by something in front of it.
    enum LookupRefusal: CaseIterable, Sendable {
        case noReceipt, noSession, otherNotFound, otherPrecondition, proxyPage

        var isMissingReceipt: Bool { self == .noReceipt || self == .noSession }

        func response() throws -> (HTTPResponse, HTTPBody?) {
            let status: HTTPResponse.Status = self == .noSession || self == .otherPrecondition ? .init(code: 412) : .notFound
            guard self != .proxyPage else {
                return (.init(status: status, headerFields: [.contentType: "text/html"]), "<html></html>")
            }
            let title = switch self {
            case .noReceipt: "Task Receipt Not Found"
            case .noSession: "Task Session Not Confirmed"
            case .otherNotFound, .proxyPage: "Not Found"
            case .otherPrecondition: "Precondition Failed"
            }
            let body = HTTPBody(try JSONEncoder().encode(Components.Schemas.ProblemDetails(title: title, status: status.code)))
            return (.init(status: status, headerFields: [.contentType: "application/problem+json"]), body)
        }
    }

    private actor LostReply {
        private(set) var requests: [Data] = []

        func record(_ bytes: Data) throws {
            requests.append(bytes)
            // Keep the accepted operation's reply, as a server would for the same idempotency key.
            if requests.count == 1 {
                throw URLError(.networkConnectionLost)
            }
        }
    }

    private struct OutcomeTransport: ClientTransport {
        let session: UUID
        let assignmentVersion: Int64
        let command: UUID
        let payload: TaskOutcomeCommand.Payload
        let confirmation: Data
        let receipt: Data
        let rejection: CompletionRejection?
        let lostReply: LostReply?
        let lookupRefusal: LookupRefusal

        private func expectIfMatch(_ fields: HTTPFields, tag: String) throws {
            #expect(fields[.ifMatch] == "%22\(tag)%22")
            let decoded = try Converter(configuration: .trove).getRequiredHeaderFieldAsURI(
                in: fields, name: "If-Match", as: String.self
            )
            #expect(decoded == "\"\(tag)\"")
        }

        private func expectCommandHeaders(_ fields: HTTPFields) throws {
            try expectIfMatch(fields, tag: session.uuidString.lowercased())
            let name = try #require(HTTPField.Name("Idempotency-Key"))
            #expect(fields[name] == command.uuidString.lowercased())
        }

        func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
            if operationID == "getParticipantTaskReceipt" {
                #expect(request.method == .get)
                #expect(body == nil)
                try expectCommandHeaders(request.headerFields)
                if rejection == .collectionClosed {
                    return try lookupRefusal.response()
                }
                if rejection == nil { #expect(await lostReply?.requests.count == 1) }
                return (.init(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(receipt))
            }
            #expect(request.method == .post)
            let body = try #require(body)
            let sent = try await Data(collecting: body, upTo: 1024)
            let reply = HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"])
            if operationID == "startTaskSession" {
                try expectIfMatch(request.headerFields, tag: String(assignmentVersion))
                let sessionID = try #require((JSONSerialization.jsonObject(with: sent) as? [String: Any])?["id"] as? String)
                #expect(UUID(uuidString: sessionID) == session)
                if let rejection, rejection == .supersededOnConfirmation {
                    return try rejection.response()
                }
                return (reply, HTTPBody(confirmation))
            }
            try expectCommandHeaders(request.headerFields)
            switch payload {
            case .completion(let response):
                #expect(operationID == "completeParticipantTask")
                #expect(sent == response)
            case .failure(let failedAt):
                #expect(operationID == "failParticipantTask")
                let body = try #require(JSONSerialization.jsonObject(with: sent) as? [String: String])
                #expect(body == ["failedAt": try TroveDateTranscoder().encode(failedAt)])
            }
            try await lostReply?.record(sent)
            #expect(rejection != .supersededOnConfirmation)
            return try rejection?.response() ?? (reply, HTTPBody(receipt))
        }
    }

    private static func receipt(
        for session: OfflineTaskSession, confirmed: Components.Schemas.TaskSession, digest: String
    ) throws -> Components.Schemas.TaskCompletionReceipt {
        .init(
            id: UUID().uuidString,
            taskId: session.assignment.id,
            sessionId: session.id.uuidString,
            consentId: confirmed.consentId,
            revision: session.assignment.revision,
            questionnaireSHA256: session.assignment.sha256,
            responseSHA256: digest,
            language: session.language,
            authored: try TroveDateTranscoder().encode(session.startedAt),
            acceptedAt: session.startedAt,
            performanceWindow: confirmed.performanceWindow,
            subjectIdentifier: confirmed.subjectIdentifier
        )
    }

    private static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            try value.encode(TroveDateTranscoder().encode(date))
        }
        return try encoder.encode(value)
    }

    private static func outcome(
        for session: OfflineTaskSession, confirmed: Components.Schemas.TaskSession, body: Data, failed: Bool, changeDigest: Bool
    ) throws -> Outcome {
        if failed {
            let failedAt = session.startedAt.addingTimeInterval(20)
            let receipt = Components.Schemas.TaskFailureReceipt(
                id: UUID().uuidString,
                taskId: session.assignment.id,
                sessionId: session.id.uuidString,
                version: session.assignment.version + 1,
                failedAt: failedAt
            )
            return .init(payload: .failure(failedAt: failedAt), receipt: .failure(receipt), encodedReceipt: try Self.encode(receipt))
        }
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let receipt = try receipt(
            for: session, confirmed: confirmed, digest: changeDigest ? String(repeating: "0", count: 64) : digest
        )
        return .init(payload: .completion(response: body), receipt: .completion(receipt), encodedReceipt: try Self.encode(receipt))
    }

    private static func outcomeFixture(
        on journal: EventDeliveryJournal,
        changeDigest: Bool = false,
        rejection: CompletionRejection? = nil,
        failed: Bool = false,
        lostReply: LostReply? = nil,
        lookupRefusal: LookupRefusal = .noReceipt
    ) async throws -> OutcomeFixture {
        let instant = Date(timeIntervalSince1970: 1_800_000_000)
        let enrollment = UUID()
        let task = Self.assignment(enrollment: enrollment, at: instant)
        let language = try #require(LanguageTag(rawValue: "de"))
        let scope = DeliveryFixture.scope
        let session = try await journal.beginOfflineTaskSession(for: task, language: language, at: instant, expectedScope: scope)
        let study = UUID()
        let subject = Components.Schemas.TaskSubjectIdentifier(
            system: "urn:trove:study:\(study.uuidString.lowercased()):participants", value: enrollment.uuidString.lowercased()
        )
        let confirmed = Components.Schemas.TaskSession(
            id: session.id.uuidString,
            taskId: task.id,
            consentId: UUID().uuidString,
            language: language,
            startedAt: instant,
            performanceWindow: .init(start: instant, end: task.cutoffAt),
            subjectIdentifier: subject
        )
        let authored = try TroveDateTranscoder().encode(instant)
        let body = Data("""
             {"resourceType":"QuestionnaireResponse","authored":"\(authored)",
              "subject":{"type":"Patient","identifier":{"system":"\(subject.system)","value":"\(subject.value)"}}}
            """.utf8)
        let outcome = try Self.outcome(
            for: session, confirmed: confirmed, body: body, failed: failed, changeDigest: changeDigest
        )
        let key = UUID()
        let queued = try await journal.stageTaskOutcome(outcome.payload, for: session, idempotencyKey: key, expectedScope: scope)
        let mock = OutcomeTransport(
            session: session.id,
            assignmentVersion: task.version,
            command: key,
            payload: outcome.payload,
            confirmation: try Self.encode(confirmed),
            receipt: outcome.encodedReceipt,
            rejection: rejection,
            lostReply: lostReply,
            lookupRefusal: lookupRefusal
        )
        let client = Client(serverURL: try #require(URL(string: "https://trove.test")), configuration: .trove, transport: mock)
        let transport = OfflineTaskTransport(client: client, scope: scope) { #expect($0 == scope) }
        return .init(study: study, command: queued, receipt: outcome.receipt, transport: transport)
    }

    @Test(arguments: [false, true])
    func networkDeliveryAcknowledgesOnlyTheExactQueuedResponse(changeDigest: Bool) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let fixture = try await Self.outcomeFixture(on: journal, changeDigest: changeDigest)
            let scope = DeliveryFixture.scope
            if changeDigest {
                await #expect(throws: DeliveryJournalError.receiptConflict) {
                    try await fixture.transport.deliver(fixture.command, study: fixture.study, from: journal)
                }
                #expect(try await journal.pendingTaskOutcomes(expectedScope: scope) == [fixture.command])
            } else {
                let delivered = try await fixture.transport.deliver(fixture.command, study: fixture.study, from: journal)
                guard case .completion(let value) = delivered, case .completion(let expected) = fixture.receipt else {
                    throw DeliveryJournalError.receiptConflict
                }
                #expect(value == expected)
                #expect(try await journal.pendingTaskOutcomes(expectedScope: scope).isEmpty)
            }
        }
    }

    @Test(arguments: [false, true])
    func lostOutcomeReplyReplaysTheSameWireCommandAfterRestart(failed: Bool) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let lostReply = LostReply()
            let fixture = try await Self.outcomeFixture(on: journal, failed: failed, lostReply: lostReply)
            let scope = DeliveryFixture.scope
            do {
                _ = try await fixture.transport.deliver(fixture.command, study: fixture.study, from: journal)
                Issue.record("The first reply should be lost after the server receives the command.")
            } catch {
                #expect(await lostReply.requests.count == 1)
                #expect(try await journal.pendingTaskOutcomes(expectedScope: scope) == [fixture.command])
            }
            await journal.close()

            let reopened = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting)
            let command = try #require(try await reopened.pendingTaskOutcomes(expectedScope: scope).first)
            #expect(command == fixture.command)
            let received = try await fixture.transport.deliver(command, study: fixture.study, from: reopened)
            switch (received, fixture.receipt) {
            case let (.completion(value), .completion(expected)): #expect(value == expected)
            case let (.failure(value), .failure(expected)): #expect(value == expected)
            default: Issue.record("The replay returned a different type of receipt.")
            }
            let requests = await lostReply.requests
            #expect(requests.count == 2)
            #expect(requests.first == requests.last)
            let enrollment = try #require(UUID(uuidString: command.session.assignment.enrollmentId))
            #expect(try await reopened.taskOutcomeStatus(id: command.taskID, enrollment: enrollment, expectedScope: scope) == .accepted)
            await reopened.close()
        }
    }

    @Test(arguments: [false, true])
    func terminalTaskRecoversTheOriginalReceiptWithoutAnotherUpload(failed: Bool) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let lostReply = LostReply()
            let fixture = try await Self.outcomeFixture(on: journal, failed: failed, lostReply: lostReply)
            let scope = DeliveryFixture.scope
            do {
                _ = try await fixture.transport.deliver(fixture.command, study: fixture.study, from: journal)
                Issue.record("The simulated first response should be lost.")
            } catch {
                #expect(await lostReply.requests.count == 1)
                #expect(try await journal.pendingTaskOutcomes(expectedScope: scope) == [fixture.command])
            }
            await journal.close()

            let reopened = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting)
            let command = try #require(try await reopened.pendingTaskOutcomes(expectedScope: scope).first)
            let received = try #require(try await fixture.transport.recoverReceipt(for: command, from: reopened))
            switch (received, fixture.receipt) {
            case let (.completion(value), .completion(expected)): #expect(value == expected)
            case let (.failure(value), .failure(expected)): #expect(value == expected)
            default: Issue.record("Lookup returned a different type of receipt.")
            }
            #expect(await lostReply.requests.count == 1)
            let enrollment = try #require(UUID(uuidString: command.session.assignment.enrollmentId))
            #expect(try await reopened.taskOutcomeStatus(id: command.taskID, enrollment: enrollment, expectedScope: scope) == .accepted)
            await reopened.close()
        }
    }

    @Test(arguments: [
        CompletionRejection.supersededOnConfirmation, .supersededOnOutcome, .futureStart, .unavailable
    ])
    func onlySupersededOutcomesLeaveThePendingQueue(rejection: CompletionRejection) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let fixture = try await Self.outcomeFixture(on: journal, rejection: rejection)
            let scope = DeliveryFixture.scope
            let failure: OfflineTaskTransport.Failure = rejection.isSuperseded
                ? .sessionSuperseded : .rejected(status: rejection.status.code)
            await #expect(throws: failure) {
                try await fixture.transport.deliver(fixture.command, study: fixture.study, from: journal)
            }
            await journal.close()

            let reopened = try EventDeliveryJournal(url: url, scope: scope, mode: .openExisting)
            let command = fixture.command
            let retained = try await reopened.stageTaskOutcome(
                command.payload, for: command.session, idempotencyKey: command.idempotencyKey, expectedScope: scope
            )
            #expect(retained == command)
            let enrollment = try #require(UUID(uuidString: command.session.assignment.enrollmentId))
            let status = try await reopened.taskOutcomeStatus(id: command.taskID, enrollment: enrollment, expectedScope: scope)
            #expect(status == (rejection.isSuperseded ? .rejected : .pending(command)))
            #expect(try await reopened.pendingTaskOutcomes(expectedScope: scope) == (rejection.isSuperseded ? [] : [command]))
            if rejection.isSuperseded {
                await #expect(throws: DeliveryJournalError.taskOutcomeConflict) {
                    try await fixture.transport.deliver(command, study: fixture.study, from: reopened)
                }
            }
            await reopened.close()
        }
    }

    /// The lost reply of an accepted outcome is recovered after the closure stopped the enrollment. Without a receipt,
    /// the outcome becomes readable as not sent once its answers are removed.
    @Test(arguments: [false, true])
    func receiptLookupFollowsTheStopOfAClosedStudy(accepted: Bool) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let lostReply = LostReply()
            let fixture = try await Self.outcomeFixture(
                on: journal, rejection: accepted ? nil : .collectionClosed, lostReply: accepted ? lostReply : nil
            )
            let scope = DeliveryFixture.scope
            let command = fixture.command
            let enrollment = try #require(UUID(uuidString: command.session.assignment.enrollmentId))
            await #expect(throws: (any Error).self) {
                try await fixture.transport.deliver(command, study: fixture.study, from: journal)
            }
            _ = try await journal.stopCollection(for: enrollment)
            #expect(try await journal.pendingTaskOutcomes(expectedScope: scope).isEmpty)
            await #expect(throws: DeliveryJournalError.sourceRevoked) {
                try await fixture.transport.recoverReceipt(for: command, from: journal)
            }
            #expect(try await journal.pendingTaskOutcomes(expectedScope: scope, enrollment: enrollment, afterClosure: true) == [command])

            let receipt = try await fixture.transport.recoverReceipt(for: command, from: journal, afterClosure: true)
            #expect((receipt != nil) == accepted)
            let status = try await journal.taskOutcomeStatus(id: command.taskID, enrollment: enrollment, expectedScope: scope)
            #expect(status == (accepted ? .accepted : .unconfirmed))
            let unsent = try await journal.unsentTaskAssignments(enrollment: enrollment, expectedScope: scope)
            #expect(unsent.map(\.id) == (accepted ? [] : [command.taskID]))
            guard !accepted else {
                await #expect(throws: DeliveryJournalError.taskOutcomeConflict) {
                    try await journal.discardUnsentTaskOutcome(command, expectedScope: scope)
                }
                return
            }

            // The closed study's answers leave the device. The assignment stays listed.
            try await journal.discardUnsentTaskOutcome(command, expectedScope: scope)
            #expect(try await journal.pendingTaskOutcomes(expectedScope: scope, enrollment: enrollment, afterClosure: true).isEmpty)
            #expect(try await journal.taskOutcomeStatus(id: command.taskID, enrollment: enrollment, expectedScope: scope) == .notSent)
            #expect(try await journal.unsentTaskAssignments(enrollment: enrollment, expectedScope: scope) == unsent)
        }
    }

    /// Only the server's own statement that it holds no receipt permits removing the answers.
    @Test(arguments: LookupRefusal.allCases)
    func onlyTheServerCanReportAMissingReceipt(refusal: LookupRefusal) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let fixture = try await Self.outcomeFixture(on: journal, rejection: .collectionClosed, lookupRefusal: refusal)
            let enrollment = try #require(UUID(uuidString: fixture.command.session.assignment.enrollmentId))
            _ = try await journal.stopCollection(for: enrollment)
            if refusal.isMissingReceipt {
                #expect(try await fixture.transport.recoverReceipt(for: fixture.command, from: journal, afterClosure: true) == nil)
            } else {
                await #expect(throws: (any Error).self) {
                    try await fixture.transport.recoverReceipt(for: fixture.command, from: journal, afterClosure: true)
                }
            }
            let pending = try await journal.pendingTaskOutcomes(
                expectedScope: DeliveryFixture.scope, enrollment: enrollment, afterClosure: true
            )
            #expect(pending == [fixture.command])
        }
    }

    /// The study can close between the acceptance and its receipt. The original receipt then still settles the outcome.
    @Test(arguments: [CompletionRejection.collectionClosed, .collectionClosedAfterAcceptance])
    func closedCollectionIsReportedUnlessTheOutcomeWasAlreadyAccepted(rejection: CompletionRejection) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let fixture = try await Self.outcomeFixture(on: journal, rejection: rejection)
            let scope = DeliveryFixture.scope
            let command = fixture.command
            let enrollment = try #require(UUID(uuidString: command.session.assignment.enrollmentId))
            if rejection == .collectionClosed {
                await #expect(throws: OfflineTaskTransport.Failure.collectionClosed) {
                    try await fixture.transport.deliver(command, study: fixture.study, from: journal)
                }
                #expect(try await journal.pendingTaskOutcomes(expectedScope: scope) == [command])
            } else {
                _ = try await fixture.transport.deliver(command, study: fixture.study, from: journal)
                #expect(try await journal.taskOutcomeStatus(id: command.taskID, enrollment: enrollment, expectedScope: scope) == .accepted)
            }
        }
    }
}
