//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import AppAuth
import Foundation
import Grove
import GroveAccount
import GroveKeychainStorage
import TroveAPIClient
import UIKit


/// GroveAccount ``AccountService`` backed by a Keycloak / OIDC identity provider.
///
/// This module mirrors the public surface of `GroveFirebaseAccount` so it can be lifted into a
/// dedicated Keycloak account-service package later without touching the embedding application.
///
/// ## Wiring
///
/// ```swift
/// AccountConfiguration(
///     service: KeycloakAccountService(
///         configuration: KeycloakConfiguration(
///             issuer: …,
///             clientID: …,
///             redirectURI: …
///         )
///     ),
///     ...
/// )
/// ```
@MainActor
public final class KeycloakAccountService: AccountService {
    private struct StoredSession: Codable {
        let authState: Data
        let registrationOwner: String?
    }

    private static let supportedKeys = AccountKeyCollection { \.accountId; \.userId; \.keycloakAccountConsole }
    private static let keychainTag = CredentialsTag.genericPassword(forService: "org.troveplatform.app.keycloak.authState")
    private static let keychainUsername = "authState"

    @Dependency(Account.self) private var account
    @Dependency(KeychainStorage.self) private var keychain
    @Dependency(ExternalAccountStorage.self) private var externalStorage

    @IdentityProvider private var signInView: KeycloakSignInView

    public let configuration: AccountServiceConfiguration

    /// Static Keycloak realm + client configuration provided by the embedding application.
    public let keycloakConfiguration: KeycloakConfiguration

    private var authState: OIDAuthState?
    private var registrationOwner: String?
    private let sessionDeletion = KeycloakSessionDeletion()
    private var authStateObserver: KeycloakAuthStateObserver?
    private let lifecycle = KeycloakSessionLifecycle()

    /// Observed through the lifecycle object; refreshes do not change the session identity.
    var sessionSnapshot: KeycloakSessionSnapshot? { lifecycle.snapshot }
    var retainedSessionRestoration: KeycloakSessionLifecycle.Restoration { lifecycle.restoration }
    var logoutWarning: KeycloakAccountError? { sessionDeletion.warning }

    var collectionFence: ParticipantCollectionRefresh.SessionFence { lifecycle.collectionFence }

    public init(configuration: KeycloakConfiguration) {
        let signInView = KeycloakSignInView()
        self._signInView = IdentityProvider(wrappedValue: signInView, section: .primary)
        self.keycloakConfiguration = configuration
        self.configuration = AccountServiceConfiguration(supportedKeys: .exactly(Self.supportedKeys)) {
            UserIdConfiguration.emailAddress
            RequiredAccountKeys { \.userId }
        }
    }

    private static func topViewController() -> UIViewController? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.rootViewController
    }

    /// Grove's account button presents thrown errors directly, outside the global error handler.
    static func sanitizedAuthorizationError(_ error: any Error) -> any Error {
        if Task.isCancelled || error is CancellationError {
            return CancellationError()
        }
        if let error = error as? KeycloakAccountError {
            return error
        }
        let providerError = error as NSError
        if providerError.domain == OIDGeneralErrorDomain,
           [OIDErrorCode.userCanceledAuthorizationFlow.rawValue, OIDErrorCode.programCanceledAuthorizationFlow.rawValue]
            .contains(providerError.code) {
            return CancellationError()
        }
        return KeycloakAccountError.authenticationFailed
    }

    public func configure() {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--reset-authentication-state") {
            clearFailedSession(generation: lifecycle.generation)
        }
        #endif

        let stream = externalStorage.updatedDetails
        Task { [weak self] in
            for await update in stream { await self?.applyExternalUpdate(update) }
        }
        let generation = lifecycle.generation
        Task { [weak self] in
            let unlocked = NotificationCenter.default.notifications(named: UIApplication.protectedDataDidBecomeAvailableNotification)
            await self?.restoreSession(generation: generation)
            for await _ in unlocked {
                guard let self else {
                    return
                }
                await self.restoreSession(generation: generation)
            }
        }
    }

    // MARK: - AccountService

    public func signIn() async throws { try await authorize(register: false) }
    public func signUp() async throws { try await authorize(register: true) }

    public func logout() async {
        // Local-only logout: the sign-in flow uses an ephemeral web session (see `authorize`),
        // so no Keycloak SSO cookie is persisted and there is nothing to clear in the browser.
        // The root presents any storage failure after the account sheet disappears.
        try? discardRetainedSession()
    }

    func dismissLogoutWarning() {
        sessionDeletion.dismissWarning()
    }

    public func delete() async throws { throw KeycloakAccountError.deletionUnsupported }

    public func updateAccountDetails(_ modifications: AccountModifications) async throws {
        guard let snapshot = sessionSnapshot else { throw KeycloakAccountError.notSignedIn }
        try validateSession(snapshot)
        var external = modifications
        external.removeModifications(for: Self.supportedKeys)
        guard !external.isEmpty else {
            return
        }
        try await lifecycle.perform(for: snapshot.generation) {
            try await KeycloakSessionScope.$expected.withValue(snapshot) {
                try await externalStorage.updateExternalStorage(with: external, for: snapshot.subject)
            }
        }
        try validateSession(snapshot)
    }

    /// Returns a non-expired access token, refreshing in-flight if needed.
    public func currentAccessToken() async throws -> String {
        guard let snapshot = sessionSnapshot else { throw KeycloakAccountError.notSignedIn }
        return try await token(for: snapshot)
    }

    func validateSession(_ snapshot: KeycloakSessionSnapshot) throws {
        if CollectionRefreshDeadline.instant != nil { try CollectionRefreshDeadline.check() }
        try lifecycle.validate(snapshot)
        guard let state = authState, identityDetails(state: state, isNew: false)?.accountId == snapshot.subject else {
            throw CancellationError()
        }
        guard state.isAuthorized else {
            throw clearFailedSession(generation: snapshot.generation) ?? .notSignedIn
        }
    }

    /// A protected command received a 401. Only its initiating session can be cleared.
    func requireReauthentication(for snapshot: KeycloakSessionSnapshot) throws {
        try lifecycle.validate(snapshot)
        try discardRetainedSession()
    }

    func token(for snapshot: KeycloakSessionSnapshot) async throws -> String {
        try validateSession(snapshot)
        guard let state = authState else { throw KeycloakAccountError.notSignedIn }
        let token: String = try await lifecycle.perform(for: snapshot.generation) {
            try await KeycloakTokenRequest.value { complete in
                state.performAction { token, _, error in
                    if let token {
                        complete(.success(token))
                    } else {
                        complete(.failure(error ?? KeycloakAccountError.tokenRefreshFailed))
                    }
                }
            }
        }
        try validateSession(snapshot)
        try? saveState(state)
        return token
    }

    // MARK: - OIDC

    private func authorize(register: Bool) async throws {
        guard let presenter = Self.topViewController() else {
            throw KeycloakAccountError.couldNotStartSession
        }
        let request = OIDAuthorizationRequest(
            configuration: serviceConfiguration(register: register),
            clientId: keycloakConfiguration.clientID,
            scopes: [OIDScopeOpenID, OIDScopeProfile, OIDScopeEmail],
            redirectURL: keycloakConfiguration.redirectURI,
            responseType: OIDResponseTypeCode,
            additionalParameters: nil
        )
        // Use an ephemeral web session so no Keycloak SSO cookie is shared with Safari or
        // persisted between sign-ins. This lets a different account sign in after logout and
        // avoids the iOS "Wants to Use … to Sign In" consent prompt.
        guard let agent = OIDExternalUserAgentIOS(presenting: presenter, prefersEphemeralSession: true) else {
            throw KeycloakAccountError.couldNotStartSession
        }
        try discardRetainedSession()
        let generation = lifecycle.generation
        do {
            let state: OIDAuthState = try await lifecycle.perform(for: generation) {
                try lifecycle.requireGeneration(generation)
                return try await withCheckedThrowingContinuation { continuation in
                    let browser: OIDExternalUserAgentSession? = OIDAuthState.authState(
                        byPresenting: request, externalUserAgent: agent
                    ) { state, error in
                        if let state {
                            continuation.resume(returning: state)
                        } else {
                            continuation.resume(throwing: error ?? KeycloakAccountError.invalidCallback)
                        }
                    }
                    lifecycle.cancelAuthorization = { browser?.cancel() }
                }
            }
            try install(state, generation: generation)
            try storeNewState(state)
            try await publishDetails(state: state, isNew: register, generation: generation)
        } catch {
            if let cleanupError = clearFailedSession(generation: generation) { throw cleanupError }
            throw Self.sanitizedAuthorizationError(error)
        }
    }

    private func serviceConfiguration(register: Bool) -> OIDServiceConfiguration {
        let issuer = keycloakConfiguration.issuer
        return OIDServiceConfiguration(
            authorizationEndpoint: issuer.appendingPathComponent("protocol/openid-connect/\(register ? "registrations" : "auth")"),
            tokenEndpoint: issuer.appendingPathComponent("protocol/openid-connect/token"),
            issuer: issuer
        )
    }

    // MARK: - Details

    func retryLoadingProfile(for snapshot: KeycloakSessionSnapshot) async {
        guard sessionSnapshot == snapshot, let state = authState, let details = account.details,
              details.accountId == snapshot.subject, details.isIncomplete else {
            return
        }
        try? await publishDetails(state: state, isNew: details.isNewUser, generation: snapshot.generation, onlyIfComplete: true)
    }

    private func publishDetails(state: OIDAuthState, isNew: Bool, generation: UUID, onlyIfComplete: Bool = false) async throws {
        try lifecycle.requireGeneration(generation)
        guard var details = identityDetails(state: state, isNew: isNew) else {
            return
        }
        guard let snapshot = sessionSnapshot else { throw CancellationError() }
        try validateSession(snapshot)
        var keys = account.configuration.keys
        keys.removeAll(Self.supportedKeys)
        let extra = try await lifecycle.perform(for: generation) {
            await KeycloakSessionScope.$expected.withValue(snapshot) {
                await externalStorage.retrieveExternalStorage(for: details.accountId, keys._keys)
            }
        }
        try lifecycle.requireGeneration(generation)
        try Task.checkCancellation()
        // The provider publishes a fresh update once the pending profile read succeeds.
        guard !onlyIfComplete || (!extra.isIncomplete && account.details?.isIncomplete == true) else {
            return
        }
        details.add(contentsOf: extra)
        account.supplyUserDetails(details)
    }

    private func applyExternalUpdate(_ update: ExternalAccountStorage.ExternallyStoredDetails) async {
        guard let state = authState,
              let identity = identityDetails(state: state, isNew: false),
              identity.accountId == update.accountId else { return }
        // Buffered notifications carry no session generation. Re-read the current session's
        // storage instead of publishing a payload from an earlier login of the same account.
        try? await publishDetails(state: state, isNew: false, generation: lifecycle.generation)
    }

    private func identityDetails(state: OIDAuthState, isNew: Bool) -> AccountDetails? {
        guard let idToken = state.lastTokenResponse?.idToken,
              let parsed = OIDIDToken(idTokenString: idToken) else { return nil }
        var details = AccountDetails()
        details.accountId = parsed.subject
        details.userId = (parsed.claims["email"] as? String)
            ?? (parsed.claims["preferred_username"] as? String)
            ?? parsed.subject
        details.isNewUser = isNew
        details.keycloakAccountConsole = "managed-by-keycloak"
        return details
    }
}


extension KeycloakAccountService {
    private func restoreSession(generation: UUID) async {
        let retained: StoredSession
        do {
            guard try sessionDeletion.shouldRestore(lifecycle, generation: generation, delete: deleteState) else {
                return
            }
            guard let stored = try readState() else {
                lifecycle.finishRestorationWithoutSession(for: generation)
                return
            }
            retained = stored
        } catch {
            // Retry when protected data becomes available.
            return
        }
        do {
            guard let state = try NSKeyedUnarchiver.unarchivedObject(ofClass: OIDAuthState.self, from: retained.authState) else {
                lifecycle.finishRestorationWithoutSession(for: generation)
                return
            }
            try install(state, generation: generation, restoring: true)
            registrationOwner = retained.registrationOwner
            // Restore the known account without requiring a live access token. Profile retrieval
            // runs independently; requests still refresh and validate tokens before network access.
            try await publishDetails(state: state, isNew: false, generation: generation)
        } catch {
            clearFailedSession(generation: generation)
        }
    }

    func retainedRegistrationOwner() throws -> String? {
        if sessionSnapshot != nil {
            return registrationOwner
        }
        guard lifecycle.restoration == .pending else {
            return nil
        }
        return try sessionDeletion.loadRetained(readState)?.registrationOwner
    }

    func confirmRegistrationOwner(_ owner: String, for snapshot: KeycloakSessionSnapshot) throws {
        try validateSession(snapshot)
        guard registrationOwner != owner else {
            return
        }
        guard let authState else { throw KeycloakAccountError.notSignedIn }
        try saveState(authState, registrationOwner: owner)
        registrationOwner = owner
    }

    private func install(_ state: OIDAuthState, generation: UUID, restoring: Bool = false) throws {
        try lifecycle.requireGeneration(generation)
        try KeycloakAuthStateBinding.validate(state, configuration: keycloakConfiguration)
        guard let identity = identityDetails(state: state, isNew: false) else {
            throw KeycloakAccountError.missingIDToken
        }
        try lifecycle.install(subject: identity.accountId, issuer: keycloakConfiguration.issuer, for: generation, restoring: restoring)
        authState = state
        let observer = KeycloakAuthStateObserver { [weak self] in self?.persistAuthState(for: generation) }
        authStateObserver = observer
        state.stateChangeDelegate = observer
    }

    private func invalidateSession() {
        registrationOwner = nil
        lifecycle.invalidate()
        authState?.stateChangeDelegate = nil
        authStateObserver = nil
        authState = nil
    }

    /// AppAuth may finish a refresh after its awaiting task was cancelled. Persist rotation and
    /// confirmed authorization failures independently of that task, without touching a newer account.
    private func persistAuthState(for generation: UUID) {
        guard lifecycle.generation == generation, let state = authState else {
            return
        }
        guard state.isAuthorized,
              (try? KeycloakAuthStateBinding.validate(state, configuration: keycloakConfiguration)) != nil,
              identityDetails(state: state, isNew: false)?.accountId == sessionSnapshot?.subject else {
            clearFailedSession(generation: generation)
            return
        }
        try? saveState(state)
    }

    @discardableResult
    private func clearFailedSession(generation: UUID) -> KeycloakAccountError? {
        guard lifecycle.generation == generation else {
            return nil
        }
        do {
            try discardRetainedSession()
            return nil
        } catch {
            return error
        }
    }

    private func discardRetainedSession() throws(KeycloakAccountError) {
        try sessionDeletion.discard(invalidate: {
            invalidateSession()
            account.removeUserDetails()
        }, delete: deleteState)
    }

    private func readState() throws -> StoredSession? {
        guard let stored = try keychain.retrieveCredentials(withUsername: Self.keychainUsername, for: Self.keychainTag) else {
            return nil
        }
        if let retained = try? JSONDecoder().decode(StoredSession.self, from: Data(stored.password.utf8)) {
            return retained
        }
        // Sessions written before registration confirmation contain a base64-encoded AppAuth archive.
        return Data(base64Encoded: stored.password).map { StoredSession(authState: $0, registrationOwner: nil) }
    }

    private func saveState(_ state: OIDAuthState) throws {
        try saveState(state, registrationOwner: registrationOwner)
    }

    private func saveState(_ state: OIDAuthState, registrationOwner: String?) throws {
        let value = try encodedState(state, registrationOwner: registrationOwner)
        try keychain.updatePassword(value, withUsername: Self.keychainUsername, for: Self.keychainTag)
    }

    private func storeNewState(_ state: OIDAuthState) throws {
        let value = try encodedState(state, registrationOwner: nil)
        try keychain.store(
            Credentials(username: Self.keychainUsername, password: value),
            for: Self.keychainTag,
            replaceDuplicates: false
        )
    }

    private func encodedState(_ state: OIDAuthState, registrationOwner: String?) throws -> String {
        let data = try NSKeyedArchiver.archivedData(withRootObject: state, requiringSecureCoding: true)
        let retained = try JSONEncoder().encode(StoredSession(authState: data, registrationOwner: registrationOwner))
        return String(decoding: retained, as: UTF8.self)
    }

    private func deleteState() throws {
        try keychain.deleteCredentials(withUsername: Self.keychainUsername, for: Self.keychainTag)
    }
}
