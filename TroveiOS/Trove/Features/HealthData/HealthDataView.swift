//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import SwiftUI


struct HealthDataView: View {
    @Environment(HealthDataModel.self) private var model
    @Environment(EnrollmentModel.self) private var enrollments
    @Environment(ProviderConnectionsModel.self) private var providers
    @Environment(\.scenePhase) private var scenePhase
    @State private var action: HealthDataModel.Action?
    @State private var accountSaveSession: KeycloakSessionSnapshot?

    var body: some View {
        NavigationStack {
            Form {
                healthKitSection
                accountSection
                ProviderConnectionsSection()
                SavedCollectionSection()
                HealthDataExplanationView()
            }
            .disabled(model.status == .signedOut || scenePhase != .active)
            .navigationTitle("Health Data")
            .refreshable {
                await model.run(.refresh)
                await model.refreshCollectionSettings()
                await enrollments.refresh()
                await providers.refresh()
            }
            .task(id: providers.sessionSnapshot) {
                await providers.refresh()
            }
            .task(id: model.sessionSnapshot) {
                await model.run(.refresh)
                await model.refreshCollectionSettings()
                await enrollments.refresh()
            }
            .task(id: scenePhase == .active ? action : nil) {
                guard scenePhase == .active, let action else {
                    return
                }
                await model.run(action)
                await model.refreshCollectionSettings()
                await enrollments.refresh()
                self.action = nil
            }
        }
        .onChange(of: scenePhase) {
            // Keep the explicit request alive while the Health permission sheet makes the app inactive.
            if scenePhase == .background { accountSaveSession = nil }
        }
        .onChange(of: model.sessionSnapshot) {
            if accountSaveSession != model.sessionSnapshot { accountSaveSession = nil }
        }
        .task(id: accountSaveSession) {
            guard let accountSaveSession else {
                return
            }
            defer {
                if self.accountSaveSession == accountSaveSession { self.accountSaveSession = nil }
            }
            guard scenePhase == .active, accountSaveSession == model.sessionSnapshot else {
                return
            }
            await model.run(.saveAccountAttributes)
        }
    }

    private var accountSection: some View {
        Section("Account Characteristics") {
            Text("""
                Save biological sex, blood type, birth date, skin type and wheelchair use from Health to your account. \
                You choose which types Health may share. \
                Saving also retries earlier readings from this device for each type you allow Health to share now. \
                Your account keeps earlier values unless the server is configured to expire them. \
                A study can see a characteristic only while you are enrolled and have agreed to share it. \
                Withdrawing ends that study’s access.
                """)
            if model.isSavingAttributes {
                ProgressView("Working…")
            } else if let feedback = model.accountStatus {
                Text(feedback.message)
            }
            Button("Review Access and Save") { accountSaveSession = model.sessionSnapshot }
                .disabled(model.isBusy)
        }
    }

    private var healthKitSection: some View {
        Section("HealthKit Data") {
            Text(model.status.message)
            if model.isReviewingDocuments {
                ProgressView("Reviewing Health Documents…")
                Button("Cancel Document Review", role: .cancel) { model.cancelDocumentReview() }
            } else if model.isBusy && !model.isSavingAttributes {
                ProgressView("Working…")
            }
            Button("Set Up This Device") { action = .setUp }
                .disabled(model.isBusy || model.status != .notSetUp)
            Button("Review Health Access") { action = .requestAccess }
                .disabled(model.isBusy || model.status == .notSetUp || model.status == .revoked)
            Button("Review Health Documents") { action = .reviewDocuments }
                .disabled(model.isBusy || model.status == .notSetUp || model.status == .revoked)
            Text("Health may ask you to approve individual documents requested by your studies.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button("Sync Available Data") { action = .manualSync }
                .disabled(model.isBusy || model.status == .notSetUp)
        }
    }
}
