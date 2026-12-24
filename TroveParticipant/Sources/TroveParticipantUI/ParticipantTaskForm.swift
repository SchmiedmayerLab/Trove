// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SwiftUI


/// Default task controls for a host that owns session access, bundle loading, and delivery.
public struct ParticipantTaskForm: View {
    /// What the current assignment permits while a locally saved response awaits upload.
    public enum PendingStatus {
        case uploadAvailable
        case outcomeRecorded
        case closed
        /// The study closed data collection without receiving the response.
        case notSent
        /// Collection stopped, and it is unknown whether the study received the response.
        case unconfirmed
    }

    public enum Status {
        case loading
        case unavailable
        case closed
        /// The enrollment's consent is still being sent, so the task cannot start yet.
        case awaitingConsent
        case pending(PendingStatus)
        case accepted
        case rejected
        case outcomeRecorded
        case ready(languages: [String], retainedLanguage: String?, isOpen: Bool)
    }

    public enum Action {
        case retry
        case start
        case upload
        case reportIncomplete
    }

    private let status: Status
    private let isBusy: Bool
    private let onAction: (Action) -> Void
    @Binding private var selectedLanguage: String?
    @Binding private var confirmFailure: Bool
    @Environment(\.locale) private var locale

    public var body: some View {
        Form {
            taskStatus
        }
        .navigationTitle(Text("Questionnaire", bundle: .module))
        .confirmationDialog(
            Text("Report an incomplete task?", bundle: .module), isPresented: $confirmFailure, titleVisibility: .visible
        ) {
            Button(role: .destructive) { onAction(.reportIncomplete) } label: { Text("Report Incomplete", bundle: .module) }
            Button(role: .cancel) {} label: { Text("Cancel", bundle: .module) }
        } message: {
            Text("The study will receive an incomplete outcome for this attempt.", bundle: .module)
        }
    }

    @ViewBuilder private var taskStatus: some View {
        switch status {
        case .loading:
            ProgressView()
        case .unavailable:
            Text("This questionnaire couldn’t be loaded.", bundle: .module)
            Button { onAction(.retry) } label: { Text("Try Again", bundle: .module) }
        case .closed:
            statusLabel("This task is closed", image: "exclamationmark.circle")
        case .awaitingConsent:
            statusLabel("Your consent is still being sent", image: "clock")
            Text("You can start this task once the study has received your consent.", bundle: .module)
            Button { onAction(.retry) } label: { Text("Try Again", bundle: .module) }
                .disabled(isBusy)
        case .pending(let pending):
            pendingOutcome(pending)
        case .accepted:
            statusLabel("Accepted by the study", image: "checkmark.circle")
        case .rejected:
            statusLabel("The study did not accept this submission", image: "exclamationmark.circle")
        case .outcomeRecorded:
            statusLabel("The study has recorded an outcome.", image: "checkmark.circle")
        case let .ready(languages, retainedLanguage, isOpen):
            administration(languages, retainedLanguage: retainedLanguage, isOpen: isOpen)
        }
    }

    public init(
        status: Status,
        selectedLanguage: Binding<String?>,
        confirmFailure: Binding<Bool>,
        isBusy: Bool,
        onAction: @escaping (Action) -> Void
    ) {
        self.status = status
        _selectedLanguage = selectedLanguage
        _confirmFailure = confirmFailure
        self.isBusy = isBusy
        self.onAction = onAction
    }

    @ViewBuilder
    private func pendingOutcome(_ pending: PendingStatus) -> some View {
        switch pending {
        case .uploadAvailable, .outcomeRecorded, .closed:
            statusLabel("Saved on this device", image: "checkmark.circle")
        case .notSent:
            statusLabel("Not sent", image: "exclamationmark.circle")
        case .unconfirmed:
            statusLabel("Receipt couldn’t be confirmed", image: "questionmark.circle")
        }
        switch pending {
        case .uploadAvailable:
            Button { onAction(.upload) } label: { Text("Upload Now", bundle: .module) }
                .disabled(isBusy)
        case .outcomeRecorded:
            Text("The study has recorded an outcome.", bundle: .module)
        case .closed:
            Text("This task is closed.", bundle: .module)
        case .notSent:
            Text("The study closed this task or its data collection before it received this response.", bundle: .module)
        case .unconfirmed:
            Text("Collection for this study stopped before the app could confirm whether the study received this response.", bundle: .module)
        }
    }

    @ViewBuilder
    private func administration(_ languages: [String], retainedLanguage: String?, isOpen: Bool) -> some View {
        if let retainedLanguage {
            LabeledContent {
                Text(verbatim: languageName(retainedLanguage))
            } label: {
                Text("Questionnaire language", bundle: .module)
            }
        } else if !languages.isEmpty {
            Picker(selection: $selectedLanguage) {
                Text("Choose a language", bundle: .module).tag(nil as String?)
                ForEach(languages, id: \.self) { tag in
                    Text(verbatim: languageName(tag)).tag(Optional(tag))
                }
            } label: {
                Text("Questionnaire language", bundle: .module)
            }
            .accessibilityIdentifier("ParticipantQuestionnaireLanguage")
        }
        if languages.isEmpty {
            Text("This questionnaire is unavailable in the selected language.", bundle: .module)
        } else if isOpen {
            Button { onAction(.start) } label: {
                if retainedLanguage == nil {
                    Text("Start Questionnaire", bundle: .module)
                } else {
                    Text("Resume Questionnaire", bundle: .module)
                }
            }
            .disabled(isBusy || (retainedLanguage ?? selectedLanguage) == nil)
            if retainedLanguage != nil {
                Button { confirmFailure = true } label: { Text("Unable to Complete", bundle: .module) }
                    .disabled(isBusy)
            }
        } else {
            Text("This questionnaire is outside its available time window.", bundle: .module)
        }
    }

    private func statusLabel(_ title: LocalizedStringKey, image: String) -> some View {
        Label { Text(title, bundle: .module) } icon: { Image(systemName: image) }
    }

    private func languageName(_ tag: String) -> String {
        locale.localizedString(forIdentifier: tag) ?? tag
    }
}
