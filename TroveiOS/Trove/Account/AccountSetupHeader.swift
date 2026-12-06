//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

@_spi(TestingSupport) import GroveAccount
import SwiftUI


struct AccountSetupHeader: View {
    @Environment(Account.self) private var account
    @Environment(KeycloakAccountService.self) private var service
    @Environment(TroveAccountStorage.self) private var storage
    @Environment(\.accountSetupState) private var setupState

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "stethoscope.circle.fill")
                .resizable()
                .frame(width: 88, height: 88)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("Trove")
                .font(.largeTitle.bold())
            if let details = account.details, details.isIncomplete,
               let snapshot = service.sessionSnapshot, snapshot.subject == details.accountId {
                if let loadState = storage.profileLoadState(for: snapshot) {
                    profileStatus(loadState, for: snapshot)
                }
            } else if account.signedIn, case .presentingExistingAccount = setupState {
                Text("You are signed in. Complete the remaining details to participate in studies.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            } else {
                Text("Sign in with your account to browse and join research studies.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.top, 32)
        .padding(.horizontal)
    }

    @ViewBuilder
    private func profileStatus(_ state: TroveAccountStorage.ProfileLoadState, for snapshot: KeycloakSessionSnapshot) -> some View {
        if state == .loading {
            ProgressView("Loading your profile…")
                .accessibilityIdentifier("account-profile-loading")
        } else {
            Text("Your profile has not loaded yet. Check your connection and try again.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        Button("Retry loading profile") {
            Task {
                await service.retryLoadingProfile(for: snapshot)
            }
        }
        .buttonStyle(.bordered)
        .disabled(state == .loading)
    }
}
