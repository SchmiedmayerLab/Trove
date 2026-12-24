//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import GroveConsent
import GroveFoundation
import SwiftUI


struct ConsentReviewView: View {
    struct Request: Identifiable {
        struct Selection {
            let revision: Int
            let locale: String
            var offer: RevisionOfferModel.Selection?
        }

        let id = UUID()
        let study: TroveAPIModule.SavedTaskStudy
        var selection: Selection?
    }

    let request: Request

    @Environment(ConsentModel.self) private var consent
    @Environment(\.dismiss) private var dismiss
    @State private var hasOpened = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if let selection {
                        context(selection)
                    }
                    if hasOpened, consent.matches(enrollment: request.study.enrollment) {
                        content
                    } else if !hasOpened || consent.phase == .idle || consent.phase == .loading {
                        ProgressView("Loading Consent…")
                    } else {
                        Button("Retry Review") { Task { await open() } }
                    }
                }
                .padding()
            }
            .navigationTitle("Consent Review")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        // The initial supported document subset has no links. Keep this boundary explicit.
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .task { await open() }
    }

    private var selection: Request.Selection? {
        if hasOpened, let context = consent.reviewContext, context.enrollmentID == request.study.enrollment.uuidString {
            return .init(revision: context.revision, locale: context.locale)
        }
        return request.selection
    }

    @ViewBuilder private var content: some View {
        switch consent.phase {
        case .idle, .loading:
            ProgressView("Loading Consent…")
        case .reviewing:
            review
        case .submitting:
            ProgressView("Submitting Consent…")
            Text("You can close this view. Reopen it to check the result before submitting again.")
        case .waiting:
            ProgressView("Submitting Consent…")
            Text("Your consent is saved and still being sent. This can take a few minutes. The app sends it for you, and you can close this view.")
        case .retryRequired:
            message
            Text("The result is not yet confirmed. Retry sends the same signed document without creating a new consent.")
            Button("Retry Submission") { Task { await consent.retry(for: request.study.enrollment) } }
        case .reviewRequired:
            message
            if request.selection != nil, !consent.isForwardReview {
                Button("Review Again") { Task { await open() } }
            }
        case .failed:
            message
            Button("Retry Review") { Task { await open() } }
        case .accepted:
            Label("Consent Recorded", systemImage: "checkmark.circle")
                .font(.headline)
            Text("Your consent record has been saved. Enrollment status is checked separately and may have changed.")
        }
    }

    @ViewBuilder private var review: some View {
        if let document = consent.document, let date = consent.reviewDate {
            if consent.isForwardReview, let selection {
                Text("Submitting this consent will update your enrollment to revision \(selection.revision).")
            }
            if let title = document.metadata.title, !title.isEmpty {
                Text(verbatim: title)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
            }
            ConsentDocumentView(consentDocument: document, consentSignatureDate: date)
                .disabled(consent.isBusy)
            Button("Submit Consent") { Task { await consent.submit() } }
                .buttonStyle(.borderedProminent)
                .disabled(document.completionState != .complete || consent.isBusy)
        }
        message
    }

    @ViewBuilder private var message: some View {
        if let message = consent.errorMessage {
            Text(message)
                .foregroundStyle(.secondary)
        }
    }

    private func context(_ selection: Request.Selection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Revision \(selection.revision)")
                .font(.headline)
            LabeledContent("Document Language", value: selection.locale)
            Text("Consent applies to this revision and language only.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func open() async {
        if let selection = request.selection {
            await consent.open(study: request.study, revision: selection.revision, locale: selection.locale, offer: selection.offer)
        } else {
            await consent.open(study: request.study)
        }
        hasOpened = true
    }
}
