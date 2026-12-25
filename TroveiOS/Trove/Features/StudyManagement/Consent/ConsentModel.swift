//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import CryptoKit
import Grove
import GroveConsent
import SwiftUI
import TroveAPIClient


@MainActor
@Observable
final class ConsentModel: Module, EnvironmentAccessible {
    enum Phase: Equatable {
        /// `waiting` sends the retained submission by itself once every task started moments ago has its place before the consent.
        case idle, loading, reviewing, submitting, waiting, retryRequired, reviewRequired, failed, accepted
    }

    struct Transport {
        typealias BundleVerifier = @MainActor (
            RevisionOfferModel.Selection, Components.Schemas.ConsentPresentationResponse, Bool
        ) async throws -> Void

        var session: @MainActor () -> KeycloakSessionSnapshot?
        var receipts: @MainActor (KeycloakSessionSnapshot, String) async throws -> [Components.Schemas.ConsentRecordResponse]
        var presentation: @MainActor (KeycloakSessionSnapshot, String, Int, String) async throws -> Components.Schemas.ConsentPresentationResponse
        var submit: @MainActor (PendingConsentCommand, KeycloakSessionSnapshot) async throws -> Components.Schemas.ConsentRecordResponse
        var loadPending: @MainActor (UUID, KeycloakSessionSnapshot) async throws -> PendingConsentCommand?
        var stage: @MainActor (PendingConsentCommand, KeycloakSessionSnapshot) async throws -> Void
        var resolve: @MainActor (PendingConsentCommand, Components.Schemas.ConsentRecordResponse?, KeycloakSessionSnapshot) async throws -> Void
        var requireReauthentication: @MainActor (KeycloakSessionSnapshot) throws -> Void
        var export: @MainActor (ConsentDocument) throws -> ConsentExport = ConsentExportBridge.export
        var startedTaskDelay: @MainActor (PendingConsentCommand, KeycloakSessionSnapshot) async throws -> TimeInterval? = { _, _ in nil }
        var wait: @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
        var offer: @MainActor (KeycloakSessionSnapshot, String) async throws -> Components.Schemas.RevisionOffer = { _, _ in
            throw ConsentFailure.unavailable
        }
        var verifyBundle: BundleVerifier = { _, _, _ in
            throw ConsentFailure.unavailable
        }
    }

    /// A submission that is being sent, or that waits for the start of a task.
    private enum Delivery {
        case sending
        case waiting(Task<Void, Never>)

        var phase: Phase {
            if case .waiting = self { .waiting } else { .submitting }
        }
    }

    private struct Review: Equatable {
        let study: TroveAPIModule.SavedTaskStudy
        var enrollmentID: String { study.enrollment.uuidString }
        let revision: Int
        let locale: String
        let offer: RevisionOfferModel.Selection?
    }

    @ObservationIgnored @Dependency(TroveAPIModule.self) var api
    @ObservationIgnored let transport: Transport?
    /// Submissions of the current session that are being sent or wait to be sent, by enrollment.
    @ObservationIgnored private var deliveries: [UUID: Delivery] = [:]
    @ObservationIgnored private var resumed: Set<UUID> = []
    /// Final refusals of submissions that were sent while their study's consent was not on screen, by enrollment.
    @ObservationIgnored private var unseenRefusals: [UUID: ConsentFailure] = [:]
    private var owner: KeycloakSessionSnapshot?
    private var review: Review?
    private var operationID: UUID?
    private var storedPhase: Phase = .idle
    private var storedDocument: ConsentDocument?
    private var storedPresentation: Components.Schemas.ConsentPresentationResponse?
    private var storedDate: Date?
    private var storedReceipt: Components.Schemas.ConsentRecordResponse?
    private var storedConfirmedSubmission: Components.Schemas.ConsentRecordResponse?
    private var failure: ConsentFailure?
    private var pending: PendingConsentCommand?

    var phase: Phase { isOwned ? storedPhase : .idle }
    var document: ConsentDocument? { isOwned ? storedDocument : nil }
    var presentation: Components.Schemas.ConsentPresentationResponse? { isOwned ? storedPresentation : nil }
    var reviewDate: Date? { isOwned ? storedDate : nil }
    var receipt: Components.Schemas.ConsentRecordResponse? { isOwned ? storedReceipt : nil }
    var confirmedSubmission: Components.Schemas.ConsentRecordResponse? { isOwned ? storedConfirmedSubmission : nil }
    var isForwardReview: Bool { isOwned && review?.offer != nil }
    var errorMessage: LocalizedStringResource? { isOwned ? failure?.message : nil }
    var isBusy: Bool { phase == .loading || phase == .submitting }
    var pendingReview: PendingConsentReview? {
        guard isOwned, let pending,
              [.submitting, .waiting, .retryRequired].contains(storedPhase) else {
            return nil
        }
        return .init(
            enrollmentID: pending.evidence.enrollmentID.uuidString,
            revision: pending.evidence.reviewedRevision,
            locale: pending.evidence.presentation.locale
        )
    }

    var reviewContext: PendingConsentReview? {
        guard isOwned, let review, review.revision > 0 else {
            return nil
        }
        return .init(enrollmentID: review.enrollmentID, revision: review.revision, locale: shownLocale ?? review.locale)
    }

    var session: KeycloakSessionSnapshot? {
        if let transport {
            return transport.session()
        }
        return api.sessionSnapshot
    }
    private var isOwned: Bool { owner != nil && owner == session }

    init(transport: Transport? = nil) { self.transport = transport }

    func synchronizeSession() {
        guard owner != session else {
            return
        }
        owner = session
        for case .waiting(let task) in deliveries.values { task.cancel() }
        deliveries = [:]
        resumed = []
        unseenRefusals = [:]
        review = nil
        operationID = nil
        storedPhase = .idle
        storedDocument = nil
        storedPresentation = nil
        storedDate = nil
        storedReceipt = nil
        storedConfirmedSubmission = nil
        pending = nil
        failure = nil
    }

    func matches(enrollment: UUID) -> Bool {
        isOwned && review?.study.enrollment == enrollment
    }

    func open(
        study: TroveAPIModule.SavedTaskStudy, revision: Int? = nil, locale: String? = nil, offer: RevisionOfferModel.Selection? = nil
    ) async {
        synchronizeSession()
        guard let owner else {
            return
        }
        let requested = Review(study: study, revision: revision ?? 0, locale: locale ?? "", offer: offer)
        if isBusy || ([.waiting, .retryRequired].contains(storedPhase) && pending?.evidence.enrollmentID == study.enrollment) {
            return
        }
        if review == requested, storedPhase == .reviewing || storedPhase == .accepted {
            return
        }
        review = requested
        let operation = UUID()
        operationID = operation
        storedPhase = .loading
        storedDocument = nil
        storedPresentation = nil
        storedDate = nil
        storedReceipt = nil
        pending = nil
        failure = nil
        do {
            if let retained = try await loadPending(study.enrollment, for: owner) {
                guard current(owner, operation) else {
                    return
                }
                pending = retained
                review = Review(study: study, revision: retained.evidence.reviewedRevision, locale: retained.evidence.presentation.locale, offer: nil)
                storedPhase = deliveries[study.enrollment]?.phase ?? .retryRequired
            } else if revision != nil, locale != nil {
                try await loadReview(requested, for: owner, operation: operation)
                if storedPhase == .reviewing { failure = unseenRefusals[study.enrollment] }
            } else {
                throw ConsentFailure.unavailable
            }
            guard current(owner, operation) else {
                return
            }
            operationID = nil
        } catch {
            guard current(owner, operation) else {
                return
            }
            failure = error as? ConsentFailure ?? .unavailable
            storedPhase = failure == .reviewRequired ? .reviewRequired : .failed
            operationID = nil
        }
    }

    private func reconcile(_ record: Components.Schemas.ConsentRecordResponse, requested: Review) throws {
        // Receipt reads remain authorized after withdrawal, unlike admission of a new
        // presentation. This restores a historical acknowledgement, never active enrollment.
        guard record.enrollmentId.lowercased() == requested.enrollmentID.lowercased(), record.revision == requested.revision,
              let proof = record.presentation, !proof.locale.isEmpty,
              UUID(uuidString: proof.presentationId) != nil,
              proof.digest.count == 64, proof.digest.allSatisfy({ "0123456789abcdef".contains($0) }),
              (record.acceptedEnrollmentVersion ?? 0) > 0, UUID(uuidString: record.id) != nil else {
            throw ConsentFailure.historicalReceipt
        }
        storedReceipt = record
        storedPresentation = nil
        storedDate = nil
        pending = nil
        storedPhase = .accepted
    }

    private func prepareReview(_ value: Components.Schemas.ConsentPresentationResponse) throws {
        storedDocument = try ConsentDocument(markdown: value.markdown)
        storedDate = Date()
        storedPresentation = value
        pending = nil
        storedPhase = .reviewing
    }

    func submit() async {
        synchronizeSession()
        guard storedPhase == .reviewing, let owner, let review, let document = storedDocument,
              let presentation = storedPresentation else { return }
        let operation = UUID()
        operationID = operation
        storedPhase = .submitting
        failure = nil
        do {
            if let offer = review.offer {
                try await verifyBeforeSubmitting(offer, presentation: presentation)
            }
            guard current(owner, operation) else {
                return
            }
            try Task.checkCancellation()
            let exported = try transport?.export(document) ?? ConsentExportBridge.export(document)
            let command = PendingConsentCommand(evidence: .init(
                enrollmentID: review.study.enrollment,
                commandID: UUID(),
                studyID: review.study.study,
                studyTitle: review.study.title,
                reviewedRevision: presentation.revision,
                reviewedBundleSHA256: review.offer?.bundleSHA256,
                clientCapabilities: review.offer?.clientCapabilities ?? RevisionOfferModel.clientCapabilities,
                presentation: presentation.presentation,
                enrollmentETag: review.offer?.stateTag ?? presentation.enrollmentETag,
                expectedEnrollmentVersion: review.offer?.stateVersion ?? presentation.enrollmentStateVersion,
                responses: exported.responses
            ), pdf: exported.pdf)
            try await stage(command, for: owner)
            guard current(owner, operation) else {
                return
            }
            pending = command
            storedDocument = nil
            operationID = nil
            await deliver(command, for: owner)
        } catch {
            guard current(owner, operation) else {
                return
            }
            operationID = nil
            failure = error is CancellationError ? nil : (error as? ConsentFailure ?? .preparationFailed)
            storedPhase = failure == .reviewRequired ? .reviewRequired : .reviewing
            if error as? DeliveryJournalError == .receiptConflict {
                storedPhase = .idle
                await open(study: review.study, revision: review.revision, locale: review.locale, offer: review.offer)
            }
        }
    }

    func retry(for enrollment: UUID) async {
        synchronizeSession()
        guard storedPhase == .retryRequired, let pending, pending.evidence.enrollmentID == enrollment, let owner else {
            return
        }
        await deliver(pending, for: owner)
    }

    /// Sends a submission that an earlier run of the app left unconfirmed. It happens once per session, or whenever the
    /// participant asks for it. The view of another study keeps its state.
    func resume(enrollment: UUID, again: Bool = false) async {
        synchronizeSession()
        guard let owner, resumed.insert(enrollment).inserted || again,
              let command = try? await loadPending(enrollment, for: owner), self.owner == owner else {
            return
        }
        await deliver(command, for: owner)
    }
}


extension ConsentModel {
    /// The locale of the consent on screen. The server can select another one than requested, and an accepted consent keeps its own.
    private var shownLocale: String? {
        (storedPresentation?.presentation ?? storedReceipt?.presentation)?.locale
    }

    /// Sends one retained submission at a time per enrollment and shows the result while its study is open.
    private func deliver(_ command: PendingConsentCommand, for owner: KeycloakSessionSnapshot) async {
        let enrollment = command.evidence.enrollmentID
        guard deliveries[enrollment] == nil else {
            return
        }
        deliveries[enrollment] = .sending
        show(.init(phase: .submitting), of: command)
        let outcome = await outcome(of: command, for: owner)
        synchronizeSession()
        guard self.owner == owner else {
            return
        }
        if let delay = outcome.delay {
            deliveries[enrollment] = .waiting(Task { [weak self] in
                guard (try? await self?.wait(delay)) != nil, let self, self.owner == owner, self.session == owner else {
                    return
                }
                self.deliveries.removeValue(forKey: enrollment)
                await self.deliver(command, for: owner)
            })
        } else {
            deliveries.removeValue(forKey: enrollment)
        }
        show(outcome, of: command)
    }

    private func show(_ outcome: SubmissionOutcome, of command: PendingConsentCommand) {
        if let receipt = outcome.receipt { storedConfirmedSubmission = receipt }
        let isShown = pending == command
        unseenRefusals[command.evidence.enrollmentID] = !isShown && outcome.phase == .reviewRequired ? outcome.failure : nil
        guard isShown else {
            return
        }
        storedPhase = outcome.phase
        failure = outcome.failure
        guard outcome.isResolved else {
            return
        }
        pending = nil
        storedReceipt = outcome.receipt
    }

    private func loadReview(_ requested: Review, for owner: KeycloakSessionSnapshot, operation: UUID) async throws {
        if let offer = requested.offer {
            guard offer.session == owner, UUID(uuidString: offer.enrollmentID) == requested.study.enrollment,
                  offer.revision == requested.revision else {
                throw ConsentFailure.reviewRequired
            }
        }
        let records = try await listReceipts(owner, requested.enrollmentID)
        guard current(owner, operation) else {
            return
        }
        if let record = records.first(where: { $0.revision == requested.revision }) {
            try reconcile(record, requested: requested)
            return
        }
        let value = try await loadPresentation(owner, requested.enrollmentID, requested.revision, requested.locale)
        guard current(owner, operation) else {
            return
        }
        try validate(value, requested: requested)
        if let offer = requested.offer {
            guard value.enrollmentStateVersion == offer.stateVersion, value.enrollmentETag == offer.stateTag else {
                throw ConsentFailure.reviewRequired
            }
            try await verifyBundle(offer, presentation: value, downloadIfMissing: true)
        }
        guard current(owner, operation) else {
            return
        }
        try Task.checkCancellation()
        try prepareReview(value)
    }

    private func verifyBeforeSubmitting(
        _ selection: RevisionOfferModel.Selection, presentation: Components.Schemas.ConsentPresentationResponse
    ) async throws {
        let offer: Components.Schemas.RevisionOffer
        do {
            if let transport {
                offer = try await transport.offer(selection.session, selection.enrollmentID)
            } else {
                offer = try await api.participantRevisionOffer(enrollmentID: selection.enrollmentID, for: selection.session)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ConsentFailure.unavailable
        }
        guard selection.matches(offer), selection.session == session else { throw ConsentFailure.reviewRequired }
        do {
            try await verifyBundle(selection, presentation: presentation, downloadIfMissing: false)
        } catch ConsentFailure.invalidPresentation {
            throw ConsentFailure.reviewRequired
        }
    }

    private func verifyBundle(
        _ selection: RevisionOfferModel.Selection,
        presentation: Components.Schemas.ConsentPresentationResponse,
        downloadIfMissing: Bool
    ) async throws {
        if let transport {
            try await transport.verifyBundle(selection, presentation, downloadIfMissing)
        } else {
            try await api.verifyOfferedConsent(selection, presentation: presentation, downloadIfMissing: downloadIfMissing)
        }
    }

    private func current(_ owner: KeycloakSessionSnapshot, _ operation: UUID) -> Bool {
        self.owner == owner && session == owner && operationID == operation
    }

    private func validate(_ value: Components.Schemas.ConsentPresentationResponse, requested: Review) throws {
        let digest = SHA256.hash(data: Data(value.markdown.utf8)).map { String(format: "%02x", $0) }.joined()
        guard value.revision == requested.revision, value.revision > 0, !value.presentation.locale.isEmpty,
              UUID(uuidString: value.presentation.presentationId) != nil, value.presentation.digest == digest,
              value.enrollmentStateVersion > 0, value.enrollmentStateVersion < Int64.max,
              !value.enrollmentETag.isEmpty else {
            throw ConsentFailure.invalidPresentation
        }
    }
}
