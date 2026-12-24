//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import GroveLocalization
import GroveStudyDefinition
import SwiftUI
import TroveAPIClient


struct SavedCollectionSection: View {
    private struct Withdrawal {
        let enrollmentID: String
        let title: String
        let session: KeycloakSessionSnapshot
    }

    @Environment(HealthDataModel.self) private var model
    @Environment(EnrollmentModel.self) private var enrollments
    @Environment(BrowseModel.self) private var studies
    @State private var withdrawal: Withdrawal?

    var body: some View {
        Section {
            if let collections = model.savedCollections.value {
                if collections.isEmpty && closedEnrollments.isEmpty { Text("No saved collection settings on this device.") }
                ForEach(collections) { collection in
                    let status = enrollments.collectionStatus(for: collection)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(title(for: collection)).font(.headline)
                        if let end = collection.plan.endsAt {
                            LabeledContent("Enrollment ends", value: end, format: .dateTime)
                            if status == .active {
                                Text(ParticipantCollectionStatus.upcomingEndMessage).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        Text(status.collectionMessage).foregroundStyle(.secondary)
                        withdrawalButton(enrollmentID: collection.id, title: title(for: collection), status: status)
                    }
                }
            } else if model.savedCollections.error == nil {
                ProgressView("Loading saved settings…")
            }
            closedEnrollmentRows
            if model.savedCollections.error != nil {
                Text("Saved collection settings could not be loaded.").foregroundStyle(.secondary)
                Button("Retry") {
                    Task {
                        await model.refreshCollectionSettings()
                        await enrollments.refresh()
                    }
                }
            }
        } header: {
            Text("Saved Collection Settings")
        } footer: {
            Text("These settings are available offline. Withdrawal stops collection on this device before contacting the study.")
            Text("Other devices learn about withdrawal when they reconnect.")
        }
        .confirmationDialog(
            "Withdraw from this study?",
            isPresented: Binding(get: { withdrawal != nil }, set: { if !$0 { withdrawal = nil } }),
            titleVisibility: .visible
        ) {
            if let withdrawal {
                Button("Withdraw", role: .destructive) { performWithdrawal(withdrawal) }
            }
            Button("Cancel", role: .cancel) { withdrawal = nil }
        } message: {
            if let withdrawal {
                Text(withdrawal.title)
                Text("You cannot enroll again after withdrawing. If you are offline, reconnect to confirm withdrawal with the study.")
            }
        }
    }

    private var closedEnrollmentRows: some View {
        // Complete discovery removes closed plans from the local collection snapshot.
        // The account-scoped enrollment response still identifies their confirmed closure.
        ForEach(closedEnrollments, id: \.id) { enrollment in
            let status = enrollments.collectionStatus(for: enrollment)
            VStack(alignment: .leading, spacing: 8) {
                Text(title(for: enrollment)).font(.headline)
                Text(status.collectionMessage).foregroundStyle(.secondary)
                withdrawalButton(enrollmentID: enrollment.id, title: title(for: enrollment), status: status)
            }
        }
    }

    private var closedEnrollments: [Trove.Enrollment] {
        enrollments.closedEnrollments(excluding: model.savedCollections.value ?? [])
    }

    @ViewBuilder
    private func withdrawalButton(enrollmentID: String, title: String, status: ParticipantCollectionStatus) -> some View {
        if !status.isWithdrawn {
            Button("Withdraw from Study", role: .destructive) {
                guard let session = model.sessionSnapshot else {
                    return
                }
                withdrawal = Withdrawal(enrollmentID: enrollmentID, title: title, session: session)
            }
            .disabled(enrollments.isMutating || !model.savedCollections.isLoaded)
        }
    }

    private func title(for collection: ParticipantCollectionState.Collection) -> String {
        collection.plan.title[.currentOrDefault] ?? collection.plan.title.first?.value ?? String(localized: "Study")
    }

    private func title(for enrollment: Trove.Enrollment) -> String {
        let study = studies.state.value?.first { $0.studyId.lowercased() == enrollment.studyId.lowercased() }
        return study?.metadata.title[.currentOrDefault] ?? String(localized: "Study")
    }

    private func performWithdrawal(_ selection: Withdrawal) {
        withdrawal = nil
        catchingTask {
            do {
                try await enrollments.withdrawSavedCollection(enrollmentId: selection.enrollmentID, for: selection.session)
            } catch {
                guard model.sessionSnapshot == selection.session else { throw CancellationError() }
                await model.refreshCollectionSettings()
                throw error
            }
            guard model.sessionSnapshot == selection.session else { throw CancellationError() }
            await model.run(.sync)
            await model.refreshCollectionSettings()
        }
    }
}
