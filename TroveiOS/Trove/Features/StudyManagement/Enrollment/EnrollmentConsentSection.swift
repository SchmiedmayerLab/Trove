//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import SwiftUI


struct EnrollmentConsentSection: View {
    private struct OfferKey: Hashable {
        let enrollmentID: String
        let revision: Int
        let stateVersion: Int64
        let reviewIsOpen: Bool
    }

    private struct PendingKey: Equatable {
        let session: KeycloakSessionSnapshot?
        let enrollment: UUID
        let phase: ConsentModel.Phase
    }

    let enrollment: Trove.Enrollment
    let study: TroveAPIModule.SavedTaskStudy
    let locale: String?
    let isEnabled: Bool
    @Binding var review: ConsentReviewView.Request?
    @Environment(TroveAPIModule.self) private var api
    @Environment(ConsentModel.self) private var consent
    @Environment(RevisionOfferModel.self) private var offers
    @Environment(EnrollmentModel.self) private var enrollments

    @State private var pendingKey: PendingKey?

    private var currentPendingKey: PendingKey {
        .init(session: api.sessionSnapshot, enrollment: study.enrollment, phase: consent.phase)
    }

    private var canAcceptConsent: Bool {
        enrollment.withdrawnAt == nil && enrollment.studyExecution != .closed && (enrollment.endsAt.map { Date() < $0 } ?? true)
    }

    var body: some View {
        Section("Consent") {
            if pendingKey == currentPendingKey || consent.pendingReview?.enrollmentID == study.enrollment.uuidString {
                Button {
                    review = .init(study: study)
                } label: {
                    Text("Resume Pending Consent", comment: "Reopen the original consent submission whose result is not yet confirmed.")
                }
            }
            if let locale, !locale.isEmpty {
                // Terminal collection or enrollment still permits review of its recorded receipt.
                Button("Review Consent") {
                    review = .init(study: study, selection: .init(revision: enrollment.currentRevision, locale: locale))
                }
                .disabled(!isEnabled)
                if canAcceptConsent {
                    offer(locale: locale)
                }
            } else {
                Text("Set your preferred language in your profile before reviewing consent.")
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: currentPendingKey) {
            let key = currentPendingKey
            guard let session = key.session else {
                return
            }
            let exists = (try? await api.hasPendingConsent(enrollment: key.enrollment, for: session)) == true
            guard !Task.isCancelled, currentPendingKey == key else {
                return
            }
            pendingKey = exists ? key : nil
            guard exists else {
                return
            }
            // A view that disappears does not interrupt the submission.
            await Task { await consent.resume(enrollment: key.enrollment) }.value
            let isPending = (try? await api.hasPendingConsent(enrollment: key.enrollment, for: session)) == true
            if !Task.isCancelled, currentPendingKey == key, !isPending {
                pendingKey = nil
            }
        }
        .task(id: OfferKey(
            enrollmentID: enrollment.id,
            revision: enrollment.currentRevision,
            stateVersion: enrollment.stateVersion,
            reviewIsOpen: review != nil
        )) {
            guard canAcceptConsent, review == nil else {
                return
            }
            await offers.reconcile(enrollment) { await enrollments.refresh() }
        }
    }

    @ViewBuilder
    private func offer(locale: String) -> some View {
        switch offers.availability(for: enrollment) {
        case .adoptable(let revision):
            Button("Review Revision \(revision)") {
                guard let selection = offers.selection(for: enrollment), selection.revision == revision else {
                    return
                }
                review = .init(study: study, selection: .init(revision: revision, locale: locale, offer: selection))
            }
            .disabled(!isEnabled)
            Text("A newer revision is available. Your enrollment changes only after you review and submit its consent.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .unsupported(let revision):
            Text("This version of the app cannot run revision \(revision). Your enrollment stays at revision \(enrollment.currentRevision).")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .notEligible(let revision):
            Text("You do not meet the requirements of revision \(revision). Your enrollment stays at revision \(enrollment.currentRevision).")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case nil:
            EmptyView()
        }
    }
}
