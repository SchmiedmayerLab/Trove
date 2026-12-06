//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import CryptoKit
import Foundation
import GroveConsent
import Testing
@testable import Trove
import TroveAPIClient


@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ConsentModelTests {
    @Test
    func uncertainRetryKeepsExactEvidenceAfterSwitchingStudies() async throws {
        let fixture = Fixture()
        fixture.submissionError = .outcomeUnknown
        let model = fixture.model()
        await fixture.open(model)
        await model.submit()
        #expect(model.phase == .retryRequired)
        let original = try #require(fixture.commands.first)
        let other = TroveAPIModule.SavedTaskStudy(study: UUID(), enrollment: UUID(), title: "Another study")
        await model.open(study: other, revision: 1, locale: "en-US")
        #expect(model.phase == .reviewing && model.matches(enrollment: other.enrollment))
        await model.open(study: fixture.study)
        #expect(model.phase == .retryRequired)
        fixture.submissionError = nil
        await model.retry(for: fixture.enrollment)
        #expect(model.phase == .accepted)
        #expect(fixture.exports == 1)
        #expect(fixture.commands == [original, original])
    }

    @Test
    func staleSubmissionRequiresExplicitReviewAndNeverResubmitsAutomatically() async {
        let fixture = Fixture()
        fixture.submissionError = .reviewRequired
        let model = fixture.model()
        await fixture.open(model)
        await model.submit()
        #expect(model.phase == .reviewRequired)
        await model.retry(for: fixture.enrollment)
        #expect(fixture.commands.count == 1)
        await fixture.open(model)
        #expect(model.phase == .reviewing)
        #expect(fixture.commands.count == 1)
        fixture.submissionError = nil
        await model.submit()
        #expect(fixture.commands.count == 2)
        #expect(fixture.commands.first?.evidence.commandID != fixture.commands.last?.evidence.commandID)
    }

    @Test(arguments: ["en-US", "de-DE"])
    func pendingReviewSurvivesNewPublicationAndProfileLanguage(locale: String) async throws {
        let fixture = Fixture()
        fixture.value.revision = 2
        fixture.submissionError = .outcomeUnknown
        let model = fixture.model()
        await model.open(study: fixture.study, revision: 2, locale: "en-US", offer: try fixture.forwardSelection())
        await model.submit()
        let original = try #require(fixture.commands.first)
        fixture.value.revision = 3
        await model.open(study: fixture.study, revision: 1, locale: locale)
        await model.open(study: fixture.study, revision: 3, locale: locale)
        let pending = try #require(model.pendingReview)
        #expect(pending.enrollmentID == fixture.enrollmentID)
        #expect(pending.revision == 2)
        #expect(pending.locale == "en-US")
        await model.open(study: fixture.study)
        #expect(model.reviewContext == pending)
        #expect(model.phase == .retryRequired)
        #expect(fixture.requestedRevisions == [2])
        fixture.submissionError = nil
        await model.retry(for: fixture.enrollment)
        #expect(model.phase == .accepted)
        #expect(fixture.commands == [original, original])
        #expect(fixture.exports == 1)
        #expect(model.pendingReview == nil)
    }

    @Test(arguments: [Optional<String>.none, "participant", "other"])
    func pendingReviewIsImmediatelyHiddenWhenSessionChanges(subject: String?) async throws {
        let fixture = Fixture()
        fixture.submissionError = .outcomeUnknown
        let model = fixture.model()
        await fixture.open(model)
        await model.submit()
        _ = try #require(model.pendingReview)
        let issuer = try #require(fixture.session?.issuer)
        fixture.session = subject.map { .init(generation: UUID(), issuer: issuer, subject: $0) }
        // Filtering must work before the root view's session-change callback runs.
        #expect(model.pendingReview == nil)
        #expect(model.phase == .idle)
        model.synchronizeSession()
        await model.retry(for: fixture.enrollment)
        #expect(model.pendingReview == nil)
        #expect(fixture.commands.count == 1)
    }

    @Test
    func inFlightSubmissionCanBeReopenedWithoutStartingAnotherCommand() async {
        let fixture = Fixture()
        let model = fixture.model()
        await fixture.open(model)
        #expect(model.pendingReview == nil)
        fixture.onSubmit = {
            #expect(model.phase == .submitting)
            #expect(model.pendingReview == .init(enrollmentID: fixture.enrollmentID, revision: 1, locale: "en-US"))
        }
        await model.submit()
        #expect(model.pendingReview == nil)
        #expect(fixture.commands.count == 1)
        #expect(fixture.commands.first?.evidence.reviewedBundleSHA256 == nil)
        #expect(model.confirmedSubmission == model.receipt)
        #expect(fixture.refreshes.count == 1)
    }

    @Test(arguments: [false, true])
    func accountChangeDuringSubmissionCannotPublishReceipt(sameSubject: Bool) async throws {
        let fixture = Fixture()
        let original = try #require(fixture.session)
        fixture.onSubmit = {
            fixture.session = .init(
                generation: UUID(),
                issuer: original.issuer,
                subject: sameSubject ? original.subject : "other"
            )
        }
        let model = fixture.model()
        await fixture.open(model)
        await model.submit()
        #expect(model.phase == .idle)
        #expect(model.receipt == nil)
        #expect(fixture.retained.count == 1)
        #expect(fixture.refreshes.isEmpty)
        model.synchronizeSession()
        await model.retry(for: fixture.enrollment)
        #expect(fixture.commands.count == 1)
        #expect(model.document == nil)
    }

    @Test(arguments: ["digest", "locale", "revision", "version"])
    func invalidPresentationNeverCreatesDocument(field: String) async {
        let fixture = Fixture()
        switch field {
        case "digest": fixture.value.presentation.digest = String(repeating: "0", count: 64)
        case "locale": fixture.value.presentation.locale = "de-DE"
        case "revision": fixture.value.revision = 2
        default: fixture.value.enrollmentStateVersion = 0
        }
        let model = fixture.model()
        await fixture.open(model)
        #expect(model.phase == .failed)
        #expect(model.document == nil)
        await model.submit()
        #expect(fixture.commands.isEmpty)
    }

    @Test
    func restartReconcilesModernReceiptWithoutNewExportOrSubmission() async {
        let fixture = Fixture()
        let original = fixture.model()
        await fixture.open(original)
        await original.submit()
        fixture.records = original.receipt.map { [$0] } ?? []
        // Withdrawal permits reading a receipt, but not requesting a new presentation.
        fixture.presentationError = .accessDenied
        let restored = fixture.model()
        await fixture.open(restored)
        #expect(restored.phase == .accepted)
        #expect(restored.receipt == original.receipt)
        #expect(restored.confirmedSubmission == nil)
        #expect(fixture.refreshes.count == 1)
        #expect(fixture.commands.count == 1)
        #expect(fixture.exports == 1)
        #expect(fixture.presentationLoads == 1)
        #expect(restored.presentation == nil)
        #expect(restored.document == nil)
    }

    @Test(arguments: ["enrollment", "proof", "locale", "digest", "version", "id"])
    func invalidHistoricalReceiptDoesNotRestoreConsent(field: String) async throws {
        let fixture = Fixture()
        let original = fixture.model()
        await fixture.open(original)
        await original.submit()
        var record = try #require(original.receipt)
        switch field {
        case "enrollment": record.enrollmentId = UUID().uuidString
        case "proof": record.presentation = nil
        case "locale": record.presentation?.locale = "de-DE"
        case "digest": record.presentation?.digest = "invalid"
        case "version": record.acceptedEnrollmentVersion = 0
        default: record.id = "invalid"
        }
        fixture.records = [record]
        let restored = fixture.model()
        await fixture.open(restored)
        #expect(restored.phase == .failed)
        #expect(restored.receipt == nil)
        #expect(restored.document == nil)
        await restored.submit()
        #expect(fixture.commands.count == 1)
        #expect(fixture.presentationLoads == 1)
    }

    @Test
    func forwardReviewSubmitsOnlyTheExplicitlyReviewedRevision() async throws {
        let fixture = Fixture()
        fixture.value.revision = 2
        fixture.value.enrollmentStateVersion = 5
        fixture.value.enrollmentETag = "\"enrollment-5\""
        let reviewed = fixture.value
        let model = fixture.model()
        let selection = try fixture.forwardSelection()
        await model.open(study: fixture.study, revision: 2, locale: "en-US", offer: selection)
        #expect(model.phase == .reviewing)
        fixture.value.revision = 3
        await model.submit()
        let command = try #require(fixture.commands.first)
        #expect(command.evidence.reviewedRevision == 2)
        #expect(command.evidence.presentation == reviewed.presentation)
        #expect(command.evidence.expectedEnrollmentVersion == 5)
        #expect(command.evidence.enrollmentETag == reviewed.enrollmentETag)
        #expect(command.evidence.reviewedBundleSHA256 == selection.bundleSHA256)
        #expect(command.evidence.clientCapabilities == selection.clientCapabilities)
        #expect(model.confirmedSubmission == model.receipt)
        #expect(model.receipt?.revision == 2)
        #expect(fixture.requestedRevisions == [2])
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


extension ConsentModelTests {
    @Test(arguments: [false, true])
    func restartReplaysLostRequestOrResponse(responseLost: Bool) async throws {
        let fixture = Fixture()
        fixture.value.revision = 2
        fixture.dropAcknowledgement = responseLost
        fixture.submissionError = responseLost ? nil : .outcomeUnknown
        let before = fixture.model()
        await before.open(study: fixture.study, revision: 2, locale: "en-US", offer: try fixture.forwardSelection())
        await before.submit()
        let original = try #require(fixture.commands.first)
        #expect(fixture.retained.first?.1 == original)
        #expect(fixture.refreshes.isEmpty)
        fixture.submissionError = nil
        fixture.value.revision = 3

        let after = fixture.model()
        await after.open(study: fixture.study, revision: 3, locale: "de-DE")
        #expect(after.pendingReview?.revision == 2)
        #expect(after.pendingReview?.locale == "en-US")
        await after.retry(for: fixture.enrollment)

        #expect(fixture.commands == [original, original])
        #expect(fixture.exports == 1)
        #expect(fixture.presentationLoads == 1)
        #expect(fixture.retained.isEmpty)
        #expect(fixture.refreshes == (after.receipt.map { [$0] } ?? []))
        if responseLost { #expect(fixture.serverReceipt == after.receipt) }
    }

    @Test
    func restartAfterStagingReplaysBeforeAnyRequestWasSent() async throws {
        let fixture = Fixture()
        let account = try #require(fixture.session)
        fixture.onStage = { fixture.session = nil }
        let before = fixture.model()
        await fixture.open(before)
        await before.submit()
        let retained = try #require(fixture.retained.first?.1)
        #expect(fixture.commands.isEmpty)

        fixture.session = .init(generation: UUID(), issuer: account.issuer, subject: account.subject)
        let after = fixture.model()
        await after.open(study: fixture.study)
        await after.retry(for: fixture.enrollment)
        #expect(fixture.commands == [retained])
        #expect(after.phase == .accepted)
        #expect(fixture.exports == 1)
    }

    @Test(arguments: ["backend", "issuer", "subject", "enrollment"])
    func unauthorizedWaitsForTheOriginalAuthorityAndEnrollment(scopeChange: String) async throws {
        let fixture = Fixture()
        let account = try #require(fixture.session)
        let backend = fixture.backend
        fixture.submissionError = .signInRequired
        let before = fixture.model()
        await fixture.open(before)
        await before.submit()
        let original = try #require(fixture.commands.first)
        #expect(fixture.session == nil)
        await before.retry(for: fixture.enrollment)
        #expect(fixture.commands == [original])

        let wrongIssuer = try #require(URL(string: "https://other-issuer.example.test"))
        fixture.session = .init(
            generation: UUID(),
            issuer: scopeChange == "issuer" ? wrongIssuer : account.issuer,
            subject: scopeChange == "subject" ? "another" : account.subject
        )
        if scopeChange == "backend" { fixture.backend = "https://other-backend.example.test" }
        let wrongStudy = TroveAPIModule.SavedTaskStudy(study: fixture.studyID, enrollment: UUID(), title: "Synthetic study")
        let after = fixture.model()
        await after.open(study: scopeChange == "enrollment" ? wrongStudy : fixture.study)
        await after.retry(for: fixture.enrollment)
        #expect(after.pendingReview == nil)
        #expect(fixture.commands == [original])
        #expect(fixture.retained.count == 1)
        #expect(fixture.refreshes.isEmpty)

        fixture.backend = backend
        fixture.session = .init(generation: UUID(), issuer: account.issuer, subject: account.subject)
        fixture.submissionError = nil
        await after.open(study: fixture.study)
        await after.retry(for: fixture.enrollment)
        #expect(after.phase == .accepted)
        #expect(fixture.commands == [original, original])
        #expect(fixture.exports == 1)
        #expect(fixture.refreshes.count == 1)
        #expect(fixture.retained.isEmpty)
    }
}


extension ConsentModelTests {
    @MainActor
    private final class Fixture {
        let enrollment = UUID()
        var enrollmentID: String { enrollment.uuidString }
        let studyID = UUID()
        var study: TroveAPIModule.SavedTaskStudy { .init(study: studyID, enrollment: enrollment, title: "Synthetic study") }
        var backend = "https://trove.example.test"
        var retained: [(DeliveryScope, PendingConsentCommand)] = []
        var refreshes: [Components.Schemas.ConsentRecordResponse] = []
        var serverReceipt: Components.Schemas.ConsentRecordResponse?
        var dropAcknowledgement = false
        var onStage: (() -> Void)?
        var session: KeycloakSessionSnapshot? = .init(
            generation: UUID(), issuer: URL(string: "https://identity.example.test/realm")!, subject: "participant"
        )
        var value: Components.Schemas.ConsentPresentationResponse
        var records: [Components.Schemas.ConsentRecordResponse] = []
        var commands: [PendingConsentCommand] = []
        var submissionError: ConsentFailure?
        var presentationError: ConsentFailure?
        var onSubmit: (() -> Void)?
        var alterReceipt = false
        var exports = 0
        var presentationLoads = 0
        var requestedRevisions: [Int] = []

        var requirements: Components.Schemas.RevisionCapabilities {
            .init(
                definitionSchemaVersion: RevisionOfferModel.clientCapabilities.definitionSchemaVersions[0],
                executionCapability: "grove-questionnaire-core-v2"
            )
        }

        init() {
            let markdown = "Review this study."
            value = .init(
                presentation: .init(
                    presentationId: UUID().uuidString,
                    locale: "en-US",
                    digest: SHA256.hash(data: Data(markdown.utf8)).map { String(format: "%02x", $0) }.joined()
                ),
                revision: 1,
                markdown: markdown,
                enrollmentStateVersion: 1,
                enrollmentETag: "\"enrollment-1\""
            )
        }

        func open(_ model: ConsentModel) async {
            await model.open(study: study, revision: 1, locale: "en-US")
        }

        func forwardSelection() throws -> RevisionOfferModel.Selection {
            .init(
                session: try #require(session),
                enrollmentID: enrollmentID,
                studyID: studyID,
                currentRevision: 1,
                revision: 2,
                bundleSHA256: String(repeating: "b", count: 64),
                stateVersion: value.enrollmentStateVersion,
                stateTag: value.enrollmentETag,
                requirements: requirements,
                clientCapabilities: RevisionOfferModel.clientCapabilities
            )
        }

        private func submit(
            _ command: PendingConsentCommand, _ session: KeycloakSessionSnapshot
        ) throws -> Components.Schemas.ConsentRecordResponse {
            let scope = try scope(for: session)
            #expect(retained.contains { $0 == (scope, command) })
            commands.append(command)
            onSubmit?()
            if let error = submissionError { throw error }
            if let receipt = serverReceipt {
                return receipt
            }
            let receipt = Components.Schemas.ConsentRecordResponse(
                id: UUID().uuidString,
                enrollmentId: command.evidence.enrollmentID.uuidString,
                revision: command.evidence.reviewedRevision,
                userResponses: command.evidence.responses,
                presentation: command.evidence.presentation,
                acceptedEnrollmentVersion: alterReceipt ? 99 : command.evidence.expectedEnrollmentVersion + 1,
                createdAt: Date()
            )
            if dropAcknowledgement {
                serverReceipt = receipt
                throw ConsentFailure.outcomeUnknown
            }
            return receipt
        }

        func scope(for session: KeycloakSessionSnapshot) throws -> DeliveryScope {
            guard self.session == session else { throw CancellationError() }
            return .init(backend: backend, issuer: session.issuer.absoluteString, subject: session.subject)
        }

        func model() -> ConsentModel {
            let offer = Components.Schemas.RevisionOffer(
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
            return ConsentModel(transport: .init(
                session: { self.session },
                receipts: { _, _ in self.records },
                presentation: { _, _, revision, _ in
                    self.presentationLoads += 1
                    self.requestedRevisions.append(revision)
                    if let error = self.presentationError { throw error }
                    return self.value
                },
                submit: submit,
                loadPending: { enrollment, session in
                    let scope = try self.scope(for: session)
                    return self.retained.first { $0.0 == scope && $0.1.evidence.enrollmentID == enrollment }?.1
                },
                stage: { command, session in
                    let scope = try self.scope(for: session)
                    self.retained.append((scope, command))
                    self.onStage?()
                },
                resolve: { command, receipt, session in
                    let scope = try self.scope(for: session)
                    self.retained.removeAll { $0.0 == scope && $0.1.evidence.commandID == command.evidence.commandID }
                    if let receipt { self.refreshes.append(receipt) }
                },
                requireReauthentication: { session in
                    _ = try self.scope(for: session)
                    self.session = nil
                },
                export: { _ in
                    self.exports += 1
                    return .init(responses: .init(), pdf: Data("%PDF-synthetic-\(self.exports)".utf8))
                },
                offer: { _, _ in offer },
                verifyBundle: { _, _, _ in }
            ))
        }
    }
}
