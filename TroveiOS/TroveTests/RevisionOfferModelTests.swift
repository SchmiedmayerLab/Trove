//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import CryptoKit
import Foundation
import Testing
@testable import Trove
import TroveAPIClient


@MainActor
@Suite(.timeLimit(.minutes(1)))
struct RevisionOfferModelTests {
    @Test
    func supportedEligibleOfferIsAdoptableOnlyForItsEnrollmentState() async throws {
        let server = Server()
        let model = server.offerModel()
        let enrollment = server.enrollment
        await model.refresh(enrollmentID: enrollment.id)
        #expect(model.availability(for: enrollment) == .adoptable(revision: 2))
        var newer = enrollment
        newer.stateVersion += 1
        #expect(model.availability(for: newer) == nil)
        newer = enrollment
        newer.currentRevision = 2
        #expect(model.availability(for: newer) == nil)
    }

    @Test(arguments: ["schema", "capability", "criteria", "invitation", "missing digest", "invalid digest", "none"])
    func offerThatCannotBeAdoptedHasNoReviewAction(change: String) async throws {
        let server = Server()
        switch change {
        case "schema": server.offer.capabilities?.definitionSchemaVersion = "99.0.0"
        case "capability": server.offer.capabilities?.executionCapability = "grove-questionnaire-core-v99"
        case "criteria": server.offer.eligibility = .participationCriteriaNotMet
        case "invitation": server.offer.eligibility = .invitationRequired
        case "missing digest": server.offer.offeredBundleSha256 = nil
        case "invalid digest": server.offer.offeredBundleSha256 = String(repeating: "B", count: 64)
        default:
            server.offer.offeredRevision = nil
            server.offer.offeredBundleSha256 = nil
            server.offer.publishedAt = nil
            server.offer.eligibility = nil
            server.offer.capabilities = nil
            server.offer.reconsentRequired = false
        }
        let model = server.offerModel()
        await model.refresh(enrollmentID: server.enrollment.id)
        let expected: RevisionOfferModel.Availability? = switch change {
        case "schema", "capability": .unsupported(revision: 2)
        case "criteria", "invitation": .notEligible(revision: 2)
        default: nil
        }
        #expect(model.availability(for: server.enrollment) == expected)
    }

    @Test(arguments: ["revision", "capability", "digest", "state tag", "cache", "account"])
    func changedOfferOrCacheDoesNotCreateACommand(field: String) async throws {
        let server = Server()
        let consent = server.consentModel()
        try await server.openOffer(consent)
        #expect(consent.phase == .reviewing)
        switch field {
        case "revision": server.offer.offeredRevision = 3
        case "capability": server.offer.capabilities?.executionCapability = "grove-questionnaire-core-v99"
        case "digest": server.offer.offeredBundleSha256 = String(repeating: "c", count: 64)
        case "state tag": server.offer.enrollmentETag = "\"different\""
        case "cache": server.bundleError = .invalidPresentation
        default:
            let session = try #require(server.session)
            server.session = .init(generation: UUID(), issuer: session.issuer, subject: "other")
        }
        await consent.submit()
        #expect(consent.phase == (field == "account" ? .idle : .reviewRequired))
        #expect(consent.pendingReview == nil)
        #expect(consent.confirmedSubmission == nil)
        #expect(server.exports == 0)
        #expect(server.commands.isEmpty)
    }

    @Test(arguments: [false, true])
    func unopenedOrMismatchedBundleCannotBeReviewed(stalePresentation: Bool) async throws {
        let server = Server()
        if stalePresentation {
            server.presentationTag = "\"stale\""
        } else {
            server.bundleError = .invalidPresentation
        }
        let consent = server.consentModel()
        try await server.openOffer(consent)
        #expect(consent.phase == (stalePresentation ? .reviewRequired : .failed))
        #expect(consent.document == nil)
        await consent.submit()
        #expect(server.commands.isEmpty)
    }

    @Test
    func lostResponseKeepsTheOriginalCommandAndOnlyReplayReportsAdoption() async throws {
        let server = Server()
        server.loseResponse = true
        let consent = server.consentModel()
        try await server.openOffer(consent)
        await consent.submit()
        #expect(consent.phase == .retryRequired)
        #expect(consent.receipt == nil && consent.confirmedSubmission == nil)
        let original = try #require(server.commands.first)
        #expect(original.evidence.reviewedBundleSHA256 == String(repeating: "b", count: 64))
        #expect(server.bundleReads == [true, false])
        server.loseResponse = false
        server.bundleError = .invalidPresentation
        await consent.retry(for: original.evidence.enrollmentID)
        #expect(consent.phase == .accepted)
        #expect(consent.confirmedSubmission == server.records.first)
        #expect(server.commands == [original, original])
        #expect(server.exports == 1)
        #expect(server.bundleReads == [true, false])
    }

    @Test(arguments: [Optional<String>.none, "other"])
    func sessionChangeHidesTheOffer(subject: String?) async throws {
        let server = Server()
        let model = server.offerModel()
        await model.refresh(enrollmentID: server.enrollment.id)
        let issuer = try #require(server.session?.issuer)
        server.session = subject.map { .init(generation: UUID(), issuer: issuer, subject: $0) }
        #expect(model.availability(for: server.enrollment) == nil)
        model.synchronizeSession()
        #expect(model.offer(for: server.enrollment) == nil)
    }

    @Test
    func failedReadOffersNothing() async {
        let server = Server()
        let model = server.offerModel()
        await model.refresh(enrollmentID: server.enrollment.id)
        server.loadError = URLError(.notConnectedToInternet)
        #expect(await model.refresh(enrollmentID: server.enrollment.id) == nil)
        #expect(model.availability(for: server.enrollment) == nil)
    }

    /// The response to an accepted adoption is lost and the app is reinstalled. The fresh app reads the server's
    /// acknowledged revision, restores the receipt and sends no second consent.
    @Test
    func reinstallAfterLostAdoptionResponseReconcilesToTheAcceptedRevision() async throws {
        let server = Server()
        server.loseResponse = true
        let consent = server.consentModel()
        try await server.openOffer(consent)
        await consent.submit()
        #expect(consent.phase == .retryRequired)
        #expect(consent.confirmedSubmission == nil)
        #expect(server.commands.count == 1)

        // The reinstalled app still holds the enrollment it listed before the lost response.
        let offers = server.offerModel()
        var reloads = 0
        await offers.reconcile(server.enrollment) { reloads += 1 }
        #expect(reloads == 1)
        #expect(offers.availability(for: server.enrollment) == nil)
        var reconciled = server.enrollment
        reconciled.currentRevision = 2
        reconciled.stateVersion = 3
        await offers.reconcile(reconciled) { reloads += 1 }
        #expect(reloads == 1 && offers.offer(for: reconciled)?.offeredRevision == nil)
        server.retained = nil // An uninstall removes the local journal.
        let restored = server.consentModel()
        await restored.open(study: server.study, revision: 2, locale: "en-US")
        #expect(restored.phase == .accepted && restored.receipt?.revision == 2)
        #expect(restored.confirmedSubmission == nil)
        #expect(server.commands.count == 1)
    }

    /// The app is reinstalled before the server accepted the adoption. The offer remains, and a new review is required.
    @Test
    func reinstallBeforeAcceptanceKeepsTheOfferAndRequiresAFreshReview() async throws {
        let server = Server()
        server.rejectSubmission = true
        let consent = server.consentModel()
        try await server.openOffer(consent)
        await consent.submit()
        #expect(consent.phase == .retryRequired)

        let offers = server.offerModel()
        var reloads = 0
        await offers.reconcile(server.enrollment) { reloads += 1 }
        #expect(reloads == 0)
        #expect(offers.availability(for: server.enrollment) == .adoptable(revision: 2))
        server.rejectSubmission = false
        server.retained = nil // An uninstall removes the local journal.
        let restored = server.consentModel()
        try await server.openOffer(restored)
        #expect(restored.phase == .reviewing)
        await restored.submit()
        #expect(restored.phase == .accepted)
        #expect(server.commands.count == 2 && server.commands[0].evidence.commandID != server.commands[1].evidence.commandID)
    }
}


extension RevisionOfferModelTests {
    /// A synthetic server holding one enrollment at revision 1 with revision 2 published.
    @MainActor
    private final class Server {
        var session: KeycloakSessionSnapshot? = .init(
            generation: UUID(), issuer: URL(string: "https://identity.example.test/realm")!, subject: "participant"
        )
        let enrollment: Trove.Enrollment
        let study: TroveAPIModule.SavedTaskStudy
        var retained: PendingConsentCommand?
        var offer: Components.Schemas.RevisionOffer
        var records: [Components.Schemas.ConsentRecordResponse] = []
        var commands: [PendingConsentCommand] = []
        var loadError: (any Error)?
        var loseResponse = false
        var rejectSubmission = false
        var bundleError: ConsentFailure?
        var bundleReads: [Bool] = []
        var exports = 0
        var presentationTag: String?
        private var accepted: [UUID: Components.Schemas.ConsentRecordResponse] = [:]
        let markdown = "Review revision 2."

        init() {
            let enrollmentID = UUID()
            let id = enrollmentID.uuidString.lowercased()
            study = .init(study: UUID(), enrollment: enrollmentID, title: "Synthetic study")
            enrollment = .init(
                id: id,
                studyId: study.study.uuidString,
                participantId: UUID().uuidString,
                currentRevision: 1,
                stateVersion: 2,
                enrolledAt: Date(),
                studyExecution: .active
            )
            offer = .init(
                enrollmentId: id,
                currentRevision: 1,
                currentBundleSha256: String(repeating: "a", count: 64),
                enrollmentStateVersion: 2,
                enrollmentETag: "\"enrollment-\(id)-v2\"",
                offeredRevision: 2,
                offeredBundleSha256: String(repeating: "b", count: 64),
                publishedAt: Date(),
                reconsentRequired: true,
                eligibility: .eligible,
                capabilities: .init(
                    definitionSchemaVersion: RevisionOfferModel.clientCapabilities.definitionSchemaVersions[0],
                    executionCapability: "grove-questionnaire-core-v2"
                )
            )
        }

        func offerModel() -> RevisionOfferModel {
            RevisionOfferModel(transport: .init(
                session: { self.session },
                load: { _, _ in
                    if let error = self.loadError { throw error }
                    return self.offer
                }
            ))
        }

        func openOffer(_ consent: ConsentModel) async throws {
            let offers = offerModel()
            await offers.refresh(enrollmentID: enrollment.id)
            let selection = try #require(offers.selection(for: enrollment))
            await consent.open(study: study, revision: selection.revision, locale: "en-US", offer: selection)
        }

        private func accept(_ command: PendingConsentCommand) throws -> Components.Schemas.ConsentRecordResponse {
            commands.append(command)
            if let record = accepted[command.evidence.commandID] {
                return record
            }
            if rejectSubmission { throw ConsentFailure.outcomeUnknown }
            let adoptedDigest = try #require(offer.offeredBundleSha256)
            #expect(command.evidence.reviewedBundleSHA256 == adoptedDigest)
            #expect(command.evidence.clientCapabilities == RevisionOfferModel.clientCapabilities)
            let record = Components.Schemas.ConsentRecordResponse(
                id: UUID().uuidString,
                enrollmentId: command.evidence.enrollmentID.uuidString,
                revision: command.evidence.reviewedRevision,
                userResponses: command.evidence.responses,
                presentation: command.evidence.presentation,
                acceptedEnrollmentVersion: command.evidence.expectedEnrollmentVersion + 1,
                createdAt: Date()
            )
            // The server commits the adoption: the enrollment advances and no longer has an offer.
            records.append(record)
            accepted[command.evidence.commandID] = record
            offer = .init(
                enrollmentId: offer.enrollmentId,
                currentRevision: command.evidence.reviewedRevision,
                currentBundleSha256: adoptedDigest,
                enrollmentStateVersion: command.evidence.expectedEnrollmentVersion + 1,
                enrollmentETag: "\"enrollment-\(offer.enrollmentId)-v\(command.evidence.expectedEnrollmentVersion + 1)\"",
                reconsentRequired: false
            )
            if loseResponse { throw ConsentFailure.outcomeUnknown }
            return record
        }

        func consentModel() -> ConsentModel {
            ConsentModel(transport: .init(
                session: { self.session },
                receipts: { _, _ in self.records },
                presentation: { _, _, revision, locale in
                    .init(
                        presentation: .init(
                            presentationId: UUID().uuidString,
                            locale: locale,
                            digest: SHA256.hash(data: Data(self.markdown.utf8)).map { String(format: "%02x", $0) }.joined()
                        ),
                        revision: revision,
                        markdown: self.markdown,
                        enrollmentStateVersion: self.offer.enrollmentStateVersion,
                        enrollmentETag: self.presentationTag ?? self.offer.enrollmentETag
                    )
                },
                submit: { command, _ in try self.accept(command) },
                loadPending: { _, _ in self.retained },
                stage: { command, _ in self.retained = command },
                resolve: { _, _, _ in self.retained = nil },
                requireReauthentication: { _ in self.session = nil },
                export: { _ in
                    self.exports += 1
                    return .init(responses: .init(), pdf: Data("%PDF-synthetic".utf8))
                },
                offer: { _, _ in self.offer },
                verifyBundle: { _, _, download in
                    self.bundleReads.append(download)
                    if let error = self.bundleError { throw error }
                }
            ))
        }
    }
}
