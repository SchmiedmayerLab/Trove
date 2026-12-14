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
        case idle, loading, reviewing, submitting, retryRequired, reviewRequired, failed, accepted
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
        var offer: @MainActor (KeycloakSessionSnapshot, String) async throws -> Components.Schemas.RevisionOffer = { _, _ in
            throw ConsentFailure.unavailable
        }
        var verifyBundle: BundleVerifier = { _, _, _ in
            throw ConsentFailure.unavailable
        }
    }

    private struct Review: Equatable {
        let study: TroveAPIModule.SavedTaskStudy
        var enrollmentID: String { study.enrollment.uuidString }
        let revision: Int
        let locale: String
        let offer: RevisionOfferModel.Selection?
    }

    @ObservationIgnored @Dependency(TroveAPIModule.self) private var api
    @ObservationIgnored private let transport: Transport?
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
              storedPhase == .submitting || storedPhase == .retryRequired else {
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
        return .init(enrollmentID: review.enrollmentID, revision: review.revision, locale: review.locale)
    }

    private var session: KeycloakSessionSnapshot? {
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
        if isBusy || (storedPhase == .retryRequired && pending?.evidence.enrollmentID == study.enrollment) {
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
                storedPhase = .retryRequired
            } else if revision != nil, locale != nil {
                try await loadReview(requested, for: owner, operation: operation)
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
              let proof = record.presentation, proof.locale == requested.locale,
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
            await sendPending()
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
        guard storedPhase == .retryRequired, pending?.evidence.enrollmentID == enrollment else {
            return
        }
        await sendPending()
    }
}


extension ConsentModel {
    private func sendPending() async {
        guard let pending, let owner, owner == session else {
            return
        }
        let operation = UUID()
        operationID = operation
        storedPhase = .submitting
        failure = nil
        do {
            let record = try await send(pending, for: owner)
            guard current(owner, operation) else {
                return
            }
            guard pending.validates(record) else { throw ConsentFailure.outcomeUnknown }
            try await resolve(pending, receipt: record, for: owner)
            guard current(owner, operation) else {
                return
            }
            storedReceipt = record
            storedConfirmedSubmission = record
            self.pending = nil
            storedPhase = .accepted
        } catch {
            guard current(owner, operation) else {
                return
            }
            await handleSubmissionFailure(error, command: pending, owner: owner, operation: operation)
        }
        if current(owner, operation) { operationID = nil }
    }

    private func handleSubmissionFailure(
        _ error: any Error, command: PendingConsentCommand, owner: KeycloakSessionSnapshot, operation: UUID
    ) async {
        storedPhase = .retryRequired
        failure = error as? ConsentFailure ?? .outcomeUnknown
        if failure == .signInRequired {
            if let transport {
                try? transport.requireReauthentication(owner)
            } else {
                try? api.requireConsentReauthentication(for: owner)
            }
            synchronizeSession()
        } else if failure == .reviewRequired {
            // Only the consent POST's 412 proves the enrollment precondition failed after the exact replay check.
            // Generic conflicts can include a command whose evidence could not be matched, so keep them queued.
            storedPhase = .submitting
            do {
                try await resolve(command, receipt: nil, for: owner)
                guard current(owner, operation) else {
                    return
                }
                pending = nil
                storedPhase = .reviewRequired
            } catch {
                guard current(owner, operation) else {
                    return
                }
                failure = .outcomeUnknown
                storedPhase = .retryRequired
            }
        }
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
        guard value.revision == requested.revision, value.revision > 0,
              value.presentation.locale == requested.locale, !requested.locale.isEmpty,
              UUID(uuidString: value.presentation.presentationId) != nil, value.presentation.digest == digest,
              value.enrollmentStateVersion > 0, value.enrollmentStateVersion < Int64.max,
              !value.enrollmentETag.isEmpty else {
            throw ConsentFailure.invalidPresentation
        }
    }

    private func listReceipts(_ session: KeycloakSessionSnapshot, _ enrollment: String) async throws -> [Components.Schemas.ConsentRecordResponse] {
        if let transport {
            return try await transport.receipts(session, enrollment)
        }
        return try await api.requireClient(for: session).getParticipantEnrollmentsEnrollmentIdConsents(
            .init(path: .init(enrollmentId: enrollment))
        ).ok.body.json
    }

    private func loadPresentation(
        _ session: KeycloakSessionSnapshot, _ enrollment: String, _ revision: Int, _ locale: String
    ) async throws -> Components.Schemas.ConsentPresentationResponse {
        if let transport {
            return try await transport.presentation(session, enrollment, revision, locale)
        }
        return try await api.requireClient(for: session).getParticipantEnrollmentsEnrollmentIdConsentPresentation(
            .init(path: .init(enrollmentId: enrollment), query: .init(locale: locale, revision: revision))
        ).ok.body.json
    }

    private func loadPending(_ enrollment: UUID, for session: KeycloakSessionSnapshot) async throws -> PendingConsentCommand? {
        if let transport {
            return try await transport.loadPending(enrollment, session)
        }
        return try await api.pendingConsent(enrollment: enrollment, for: session)
    }

    private func stage(_ command: PendingConsentCommand, for session: KeycloakSessionSnapshot) async throws {
        if let transport {
            try await transport.stage(command, session)
        } else {
            try await api.stageConsent(command, for: session)
        }
    }

    private func resolve(
        _ command: PendingConsentCommand, receipt: Components.Schemas.ConsentRecordResponse?, for session: KeycloakSessionSnapshot
    ) async throws {
        if let transport {
            try await transport.resolve(command, receipt, session)
        } else {
            try await api.resolveConsent(command, receipt: receipt, for: session)
        }
    }

    private func send(
        _ command: PendingConsentCommand, for session: KeycloakSessionSnapshot
    ) async throws -> Components.Schemas.ConsentRecordResponse {
        if let transport {
            return try await transport.submit(command, session)
        }
        let client = try api.requireClient(for: session, reauthenticateOnUnauthorized: true)
        switch try await client.postParticipantEnrollmentsEnrollmentIdConsents(command.input()) {
        case .created(let response): return try response.body.json
        case .preconditionFailed(let response):
            guard try response.body.applicationProblemJson.status == 412 else { throw ConsentFailure.outcomeUnknown }
            throw ConsentFailure.reviewRequired
        case .unauthorized: throw ConsentFailure.signInRequired
        case .forbidden, .notFound: throw ConsentFailure.accessDenied
        case .badRequest: throw ConsentFailure.invalidPresentation
        case .conflict, .undocumented: throw ConsentFailure.outcomeUnknown
        }
    }
}
