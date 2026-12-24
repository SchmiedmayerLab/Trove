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


extension ConsentModelTests {
    /// Answers every request like a gateway in front of the server.
    private struct Gateway: ClientTransport {
        let status: Int

        func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
            (.init(status: .init(code: status), headerFields: [.contentType: "text/html"]), "<html></html>")
        }
    }

    /// The records read after a refusal show that no attempt was accepted, so the same submission can never succeed.
    @Test(arguments: [ConsentFailure.refused, .accessDenied, .submissionTooLarge])
    func refusedSubmissionLeavesTheDeviceAndCanBeReviewedAgain(refusal: ConsentFailure) async {
        let fixture = Fixture()
        let model = fixture.model()
        await fixture.open(model)
        fixture.submissionError = refusal
        await model.submit()
        #expect(model.phase == .reviewRequired)
        #expect(model.errorMessage == refusal.message)
        #expect(fixture.retained.isEmpty)
        #expect(fixture.refreshes.isEmpty)
        fixture.submissionError = nil
        await fixture.open(model)
        await model.submit()
        #expect(model.phase == .accepted)
        #expect(fixture.exports == 2)
    }

    /// The server refuses the records of an enrollment it no longer shows, so waiting for them would block its tasks for good.
    @Test(arguments: [ConsentFailure.refused, .accessDenied])
    func refusedSubmissionWhoseRecordsAreRefusedLeavesTheDevice(refusal: ConsentFailure) async {
        let fixture = Fixture()
        let model = fixture.model()
        await fixture.open(model)
        fixture.submissionError = .accessDenied
        fixture.recordsError = refusal
        await model.submit()
        #expect(model.phase == .reviewRequired)
        #expect(model.errorMessage == ConsentFailure.accessDenied.message)
        #expect(fixture.retained.isEmpty)
    }

    /// A refusal that arrives while an earlier submission is sent again is shown with the next review of that study.
    @Test(arguments: [ConsentFailure.refused, .accessDenied, .submissionTooLarge, .reviewRequired])
    func refusalDuringResumeIsShownWithTheNextReview(refusal: ConsentFailure) async {
        let fixture = Fixture()
        fixture.submissionError = .outcomeUnknown
        let before = fixture.model()
        await fixture.open(before)
        await before.submit()
        fixture.submissionError = refusal
        let model = fixture.model()
        await model.resume(enrollment: fixture.enrollment)
        #expect(model.phase == .idle && fixture.retained.isEmpty)
        let other = TroveAPIModule.SavedTaskStudy(study: UUID(), enrollment: UUID(), title: "Another study")
        await model.open(study: other, revision: 1, locale: "en-US")
        #expect(model.phase == .reviewing && model.errorMessage == nil)
        await fixture.open(model)
        #expect(model.phase == .reviewing)
        #expect(model.errorMessage == refusal.message)
        fixture.submissionError = nil
        await model.submit()
        #expect(model.phase == .accepted && model.errorMessage == nil)
    }

    @Test(arguments: [ConsentFailure.outcomeUnknown, .unavailable, .refused])
    func submissionWithoutADefiniteAnswerStays(failure: ConsentFailure) async {
        let fixture = Fixture()
        let model = fixture.model()
        await fixture.open(model)
        fixture.submissionError = failure
        fixture.recordsError = .unavailable
        await model.submit()
        #expect(model.phase == .retryRequired)
        #expect(fixture.retained.count == 1)
    }

    @Test
    func aSubmissionAcceptedBeforeTheRefusalIsAcknowledged() async throws {
        let fixture = Fixture()
        let model = fixture.model()
        await fixture.open(model)
        fixture.dropAcknowledgement = true
        await model.submit()
        #expect(model.phase == .retryRequired)
        let receipt = try #require(fixture.serverReceipt)
        fixture.records = [receipt]
        fixture.submissionError = .refused
        await model.retry(for: fixture.enrollment)
        #expect(model.phase == .accepted)
        #expect(model.confirmedSubmission == receipt)
        #expect(fixture.retained.isEmpty && fixture.refreshes == [receipt])
    }

    @Test(arguments: [400, 408, 413, 415, 422, 429, 451, 500, 502])
    func onlyAClientErrorIsADefiniteRefusal(status: Int) {
        let expected: ConsentFailure = switch status {
        case 408, 429, 500...: .outcomeUnknown
        default: .refused
        }
        let problem = UndocumentedPayload(headerFields: [.contentType: "application/problem+json; charset=utf-8"], body: nil)
        #expect(throws: expected) { try ConsentModel.record(from: .undocumented(statusCode: status, problem)) }
        #expect(throws: expected) { try ConsentModel.records(from: .undocumented(statusCode: status, problem)) }
    }

    /// The gateway does not know the submission, so its refusal must not remove a signed consent.
    @Test(arguments: [400, 403, 404, 409, 421, 451])
    func aGatewayAnswerKeepsTheSubmission(status: Int) async throws {
        let fixture = Fixture()
        let model = fixture.model()
        await fixture.open(model)
        fixture.submissionError = .outcomeUnknown
        await model.submit()
        let command = try #require(fixture.commands.first)
        let client = Client(serverURL: try #require(URL(string: "https://trove.example.test")), transport: Gateway(status: status))
        var failure: ConsentFailure?
        do {
            _ = try ConsentModel.record(from: await client.postParticipantEnrollmentsEnrollmentIdConsents(command.input()))
        } catch {
            failure = error as? ConsentFailure ?? .outcomeUnknown
        }
        #expect(failure == .outcomeUnknown)
    }

    @Test
    func aProblemOfAnotherStatusIsNotTheServersRefusal() {
        let answer = Operations.PostParticipantEnrollmentsEnrollmentIdConsents.Output.forbidden(.init(
            body: .applicationProblemJson(.init(title: "Bad Gateway", status: 502))
        ))
        #expect(throws: ConsentFailure.outcomeUnknown) { try ConsentModel.record(from: answer) }
    }

    @Test
    func recordsOfAnotherAccountAreRefused() {
        let missing = Operations.GetParticipantEnrollmentsEnrollmentIdConsents.Output.notFound(.init(
            body: .applicationProblemJson(.init(title: "Not Found", status: 404))
        ))
        #expect(throws: ConsentFailure.accessDenied) { try ConsentModel.records(from: missing) }
    }

    @Test
    func conflictIsADefiniteRefusal() {
        let conflict = Operations.PostParticipantEnrollmentsEnrollmentIdConsents.Output.conflict(.init(
            body: .applicationProblemJson(.init(title: "Conflict", status: 409))
        ))
        #expect(throws: ConsentFailure.refused) { try ConsentModel.record(from: conflict) }
    }

    @Test
    func mismatchedReceiptLeavesOriginalCommandRetryable() async {
        let fixture = Fixture()
        fixture.alterReceipt = true
        let model = fixture.model()
        await fixture.open(model)
        await model.submit()
        #expect(model.phase == .retryRequired)
        #expect(model.receipt == nil)
        fixture.alterReceipt = false
        await model.retry(for: fixture.enrollment)
        #expect(model.phase == .accepted)
        #expect(fixture.commands.first == fixture.commands.last)
    }
}


extension ConsentModelTests.Fixture {
    var offer: Components.Schemas.RevisionOffer {
        .init(
            enrollmentId: enrollmentID,
            currentRevision: 1,
            currentBundleSha256: String(repeating: "a", count: 64),
            enrollmentStateVersion: value.enrollmentStateVersion,
            enrollmentETag: value.enrollmentETag,
            offeredRevision: 2,
            offeredBundleSha256: String(repeating: "b", count: 64),
            reconsentRequired: true,
            eligibility: .eligible,
            capabilities: requirements
        )
    }
}
