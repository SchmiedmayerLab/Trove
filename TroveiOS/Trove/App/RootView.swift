//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import GroveAccount
import SwiftUI


/// Study browsing requires a complete server profile. A restored local identity can still
/// reach saved collection settings and withdrawal while profile discovery is unavailable.
struct RootView: View {
    @Environment(Account.self) private var account: Account?
    @Environment(KeycloakAccountService.self) private var keycloak
    @Environment(CollectionRefreshRuntime.self) private var collectionRefresh
    @Environment(TroveAPIModule.self) private var api
    @Environment(EnrollmentModel.self) private var enrollments
    @Environment(BrowseModel.self) private var studies
    @Environment(ConsentModel.self) private var consents
    @Environment(RevisionOfferModel.self) private var offers
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if isAccountSetupComplete {
                TabView {
                    Tab("Studies", systemImage: "list.bullet.rectangle") {
                        BrowseView()
                    }
                    Tab("Study Tasks", systemImage: "checklist") { ParticipantSavedTasks() }
                    Tab("Health Data", systemImage: "heart.text.square") {
                        HealthDataView()
                    }
                }
                .id(api.sessionSnapshot)
            } else if hasAccountIdentity {
                TabView {
                    Tab("Account Setup", systemImage: "person.crop.circle") { OnboardingView() }
                    Tab("Study Tasks", systemImage: "checklist") { ParticipantSavedTasks() }
                    Tab("Health Data", systemImage: "heart.text.square") { HealthDataView() }
                }
                .id(api.sessionSnapshot)
            } else {
                OnboardingView()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let warning = keycloak.logoutWarning, let presentation = ErrorPresentation(warning) {
                VStack(alignment: .leading) {
                    Text(presentation.message)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("OK", action: keycloak.dismissLogoutWarning)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(.regularMaterial)
            }
        }
        .onChange(of: api.sessionSnapshot) {
            ErrorHandler.shared.currentError = nil
            enrollments.synchronizeSession()
            studies.synchronizeSession()
            consents.synchronizeSession()
            offers.synchronizeSession()
        }
        .task(id: api.sessionSnapshot) {
            await api.synchronizeParticipantTaskReminderSession(for: api.sessionSnapshot)
        }
        .onChange(of: consents.confirmedSubmission?.id) {
            guard consents.confirmedSubmission != nil, let session = api.sessionSnapshot else {
                return
            }
            Task {
                guard api.sessionSnapshot == session else {
                    return
                }
                await enrollments.refresh()
            }
        }
        .task(id: scenePhase == .active && isAccountSetupComplete ? api.sessionSnapshot : nil) {
            if scenePhase == .active, isAccountSetupComplete, !Task.isCancelled {
                collectionRefresh.registrationOpportunity()
            }
        }
        .task(id: scenePhase == .active ? api.sessionSnapshot : nil) {
            guard scenePhase == .active, let session = api.sessionSnapshot else {
                return
            }
            // Restore committed reminders before roster, task or upload requests.
            try? await api.reconcileParticipantTaskReminders(for: session)
            guard !Task.isCancelled, api.sessionSnapshot == session else {
                return
            }
            try? await api.recoverParticipantTasks(for: session)
        }
        .environment(ErrorHandler.shared)
        .handlesErrors()
    }

    /// The session snapshot exists before sign-in publishes the account. Replacing the onboarding
    /// hierarchy at that point would cancel the sign-in task that its button owns.
    private var hasAccountIdentity: Bool {
        guard let account, account.signedIn, let details = account.details,
              let session = api.sessionSnapshot else {
            return false
        }
        return session.subject == details.accountId
    }

    private var isAccountSetupComplete: Bool {
        guard hasAccountIdentity, let details = account?.details else {
            return false
        }
        return !details.isIncomplete && details.hasRequiredProfileFields
    }
}
