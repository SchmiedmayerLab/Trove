//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import Logging
import SQLKit


/// Refreshes stored tokens. One refresh per connection runs at a time, and a new token is stored before it is used.
///
/// A refresh whose answer was lost is sent again with the same token. Withings keeps the previous refresh token valid until the
/// new access token is used, or for eight hours. See https://support.withings.com/hc/en-us/articles/360018514178. Oura and
/// Google document no such overlap, so linking their accounts needs another rule for a lost answer.
struct ProviderCredentialService: Sendable {
    /// Locks the connection and checks again that the caller may use its tokens.
    private typealias Authority = @Sendable (any Database) async throws -> Access

    private struct Access: Sendable {
        let connection: ProviderConnection
        let audit: AuditEvent.Context
    }

    private struct Dispatch: Sendable {
        let connection: ProviderConnection
        let registration: ProviderRegistration
        let credentials: ProviderCredentials
        let refreshID: UUID?
        let audit: AuditEvent.Context
    }

    /// What a failed refresh says about the stored token.
    private enum Failure: String {
        /// No answer about the token arrived, or the new token could not be stored.
        case lost
        /// The provider refused the token.
        case refused
        /// The provider answered with something that this server cannot read.
        case unrecognized

        init(answer error: any Error) {
            self = switch error as? ProviderFailure {
            case .reauthorizationRequired, .scopeLost, .ambiguousAccount: .refused
            case .invalidPayload, .unavailable, .capacityExceeded: .unrecognized
            default: .lost
            }
        }
    }

    /// A request ends after 30 seconds, so a refresh that is older than this no longer runs.
    static let maximumRefreshDuration: TimeInterval = 300
    /// A failed renewal is repeated well within the eight hours in which Withings accepts the previous refresh token.
    static let renewalRetryDelay: TimeInterval = 3600
    /// After this time an answer that this server cannot read counts as a refusal, because Withings does not document how it
    /// refuses a refresh token. After the same time the app offers to authorize again, whether or not the link has ended.
    static let maximumRefusalDuration: TimeInterval = 3 * 86_400

    let database: any Database
    let vault: ProviderCredentialVault
    let authorization: any ProviderAuthorizationClient

    /// An idle link is renewed once in this range of days. The random part spreads links that were created together. The upper
    /// end stays well below the shortest documented lifetime of an unused token, which is six months at Google.
    static func renewal(after now: Date) -> Date {
        now.addingTimeInterval(.random(in: 75...105) * 86_400)
    }

    /// Locks a link that may keep its tokens. This depends on the participant and the registration, never on a consent.
    private static func lock(_ initial: ProviderConnection, on database: any Database) async throws -> ProviderConnection {
        try await ProviderSQL.lockParticipant(initial.participantID, on: database)
        _ = try await ProviderRegistrationStore.requireApproved(initial.registrationID, on: database, lock: true)
        let connection = try await ProviderSQL.connection(initial.id, on: database)
        guard connection.generation == initial.generation, connection.status == .active else { throw ProviderFailure.fenced }
        return connection
    }

    /// A wrong client secret, a blocked network and a changed answer format fail for every link of a registration. A refusal
    /// therefore ends a link only when another one was refreshed after the refusal was first seen and before this refresh began.
    private static func endsLink(_ connection: ProviderConnection, failure: Failure, on database: any Database) async throws -> Bool {
        guard failure != .lost, let refusedSince = connection.refreshRefusedSince, let startedAt = connection.refreshStartedAt,
              failure == .refused || refusedSince.addingTimeInterval(maximumRefusalDuration) <= startedAt,
              let row = try await ProviderSQL.sql(database)
                .raw("SELECT last_refresh FROM provider_registrations WHERE id = \(bind: connection.registrationID)")
                .first(),
              let lastRefresh = try row.decode(column: "last_refresh", as: Date?.self) else {
            return false
        }
        return refusedSince < lastRefresh && lastRefresh < startedAt
    }

    func credentials(for authority: ProviderWorkerAuthority, now: Date = Date()) async throws -> ProviderCredentials {
        try await credentials(now: now) { database in
            let authorized = try await authority.lock(on: database, now: max(now, Date()))
            return .init(connection: authorized.connection, audit: authorized.audit)
        }
    }

    /// Refreshes the token of an idle link so that it does not expire. It reads no data, so it needs no consent.
    func renew(_ connectionID: UUID, worker: ProviderWorkerIdentity, now: Date) async throws {
        let initial = try await ProviderSQL.connection(connectionID, on: database)
        // Set before the request, so that a stopped process waits like a failure.
        try await ProviderSQL.sql(database)
            .raw("""
                UPDATE provider_connections SET renew_after = \(bind: now.addingTimeInterval(Self.renewalRetryDelay))
                WHERE id = \(bind: connectionID)
                """)
            .run()
        _ = try await credentials(now: now) { database in
            let connection = try await Self.lock(initial, on: database)
            return .init(connection: connection, audit: try await worker.audit(participantID: connection.participantID, on: database))
        }
    }

    private func credentials(now: Date, authority: @escaping Authority) async throws -> ProviderCredentials {
        guard let dispatch = try await prepare(authority, now: now) else { throw ProviderFailure.reauthorizationRequired }
        guard let refreshID = dispatch.refreshID else {
            return dispatch.credentials
        }
        let refreshed = try await refresh(dispatch, refreshID: refreshID)
        // A consent can end during the refresh. The link keeps the new token, and no data is requested with it.
        _ = try await database.transaction { try await authority($0) }
        return refreshed
    }

    private func refresh(_ dispatch: Dispatch, refreshID: UUID) async throws -> ProviderCredentials {
        let refreshed: ProviderCredentials
        do {
            refreshed = try await authorization.refresh(registration: dispatch.registration, credentials: dispatch.credentials)
            try refreshed.validate(requiredScopes: dispatch.registration.scopes, at: Date())
            guard refreshed.accountID == dispatch.credentials.accountID else { throw ProviderFailure.ambiguousAccount }
        } catch {
            let failure = Failure(answer: error)
            let isEnded = try await settle(dispatch, refreshID: refreshID, failure: failure)
            if error is CancellationError { throw error }
            log(isEnded ? "Provider link ended" : "Provider token refresh failed", dispatch: dispatch, failure: failure)
            if isEnded { throw ProviderFailure.reauthorizationRequired }
            throw error
        }
        do {
            try await store(refreshed, dispatch: dispatch, refreshID: refreshID)
        } catch {
            _ = try await settle(dispatch, refreshID: refreshID, failure: .lost)
            log("Refreshed provider token was not stored", dispatch: dispatch, failure: .lost)
            throw error
        }
        return refreshed
    }

    /// Never logs the error itself, because it can stem from an answer that holds credentials.
    private func log(_ message: Logger.Message, dispatch: Dispatch, failure: Failure) {
        database.logger.warning(message, metadata: [
            "registrationID": .string(dispatch.connection.registrationID.uuidString),
            "connectionID": .string(dispatch.connection.id.uuidString),
            "failure": .string(failure.rawValue)
        ])
    }

    private func store(_ refreshed: ProviderCredentials, dispatch: Dispatch, refreshID: UUID) async throws {
        try await database.transaction { transaction in
            let current = try await Self.lock(dispatch.connection, on: transaction)
            guard current.refreshState == .dispatched, current.refreshID == refreshID,
                  current.credentialVersion == dispatch.connection.credentialVersion,
                  current.credentialVersion < Int64.max else { throw ProviderFailure.fenced }
            let version = current.credentialVersion + 1
            let context = ProviderCredentialVault.Context(
                participantID: current.participantID,
                registrationID: current.registrationID,
                recordID: current.id,
                version: version,
                purpose: .participantCredential
            )
            let bytes = Data(try ProviderSQL.encode(refreshed, maximumBytes: 65_536).utf8)
            let sealed = try ProviderSQL.encode(self.vault.seal(bytes, context: context), maximumBytes: 90_000)
            try await ProviderSQL.sql(transaction)
                .raw("""
                    UPDATE provider_connections SET credential_version = \(bind: version), credential_envelope = \(bind: sealed),
                        refresh_state = 'ready', refresh_id = NULL, refresh_started_at = NULL, refresh_refused_since = NULL,
                        renew_after = \(bind: Self.renewal(after: Date())) WHERE id = \(bind: current.id)
                    """)
                .run()
            try await ProviderSQL.sql(transaction)
                .raw("UPDATE provider_registrations SET last_refresh = \(bind: Date()) WHERE id = \(bind: current.registrationID)")
                .run()
            try await AuditRepository.recordMutation(.init(
                context: dispatch.audit,
                action: .providerCredentialRotated,
                scope: .participantProvider(participantID: current.participantID, registrationID: current.registrationID),
                target: .init(id: current.id, version: String(version))
            ), on: transaction)
        }
    }

    /// The provider refused a data request although the token had not expired. The next attempt refreshes the token first, and
    /// only that refresh can end the link. A successful refresh does not show that data requests work again, so only an accepted
    /// page clears this.
    func reject(_ authority: ProviderWorkerAuthority) async throws {
        try await database.transaction { transaction in
            let authorized = try await authority.lock(on: transaction)
            guard authorized.connection.status == .active, authorized.connection.refreshState == .ready else {
                return
            }
            try await ProviderSQL.sql(transaction)
                .raw("""
                    UPDATE provider_connections SET data_refused_since = COALESCE(data_refused_since, \(bind: Date()))
                    WHERE id = \(bind: authorized.connection.id)
                    """)
                .run()
        }
    }

    /// Returns nil when the participant has to authorize again. The connection then says so.
    private func prepare(_ authority: @escaping Authority, now: Date) async throws -> Dispatch? {
        try await database.transaction { transaction in
            let access = try await authority(transaction)
            let connection = access.connection
            let approved = try await ProviderRegistrationStore.requireApproved(connection.registrationID, on: transaction)
            guard connection.refreshState != .uncertain, let envelope = connection.credentialEnvelope else {
                return nil
            }
            // Another worker is refreshing, or stopped before it learned the answer. Then the refresh is repeated.
            let isRunning = connection.refreshState == .dispatched
                && connection.refreshStartedAt.map { $0.addingTimeInterval(Self.maximumRefreshDuration) > Date() } ?? false
            guard !isRunning else { throw ProviderFailure.transient }
            let bytes = try self.vault.open(envelope, context: connection.credentialContext)
            let credentials: ProviderCredentials
            do { credentials = try JSONDecoder().decode(ProviderCredentials.self, from: bytes) } catch { throw ProviderFailure.unavailable }
            guard approved.configuration.scopes.isSubset(of: credentials.scopes) else { throw ProviderFailure.scopeLost }
            // Credentials that remain valid beyond the dispatch need no refresh fence, unless the provider refused them.
            let isUsable = credentials.expiresAt > now.addingTimeInterval(120) && connection.dataRefusedSince == nil
            let refreshID: UUID? = isUsable ? nil : UUID()
            if let refreshID { try await self.dispatch(refreshID, access: access, on: transaction) }
            return Dispatch(
                connection: connection,
                registration: approved.configuration,
                credentials: credentials,
                refreshID: refreshID,
                audit: access.audit
            )
        }
    }

    private func dispatch(_ refreshID: UUID, access: Access, on transaction: any Database) async throws {
        try await ProviderSQL.sql(transaction)
            .raw("""
                UPDATE provider_connections SET refresh_state = 'dispatched', refresh_id = \(bind: refreshID),
                    refresh_started_at = \(bind: Date()) WHERE id = \(bind: access.connection.id)
                """)
            .run()
        try await AuditRepository.recordMutation(.init(
            context: access.audit,
            action: .providerRefreshDispatched,
            scope: .participantProvider(participantID: access.connection.participantID, registrationID: access.connection.registrationID),
            target: .init(id: refreshID, version: String(access.connection.credentialVersion))
        ), on: transaction)
    }

    /// Ends the link, or keeps the stored token for another attempt. Returns whether the link ended.
    private func settle(_ dispatch: Dispatch, refreshID: UUID, failure: Failure) async throws -> Bool {
        try await database.transaction { transaction in
            try await ProviderSQL.lockParticipant(dispatch.connection.participantID, on: transaction)
            let current = try await ProviderSQL.connection(dispatch.connection.id, on: transaction)
            // Disconnect/relink supersedes this refresh. Never overwrite its new credentials or status.
            guard current.generation == dispatch.connection.generation,
                  current.credentialVersion == dispatch.connection.credentialVersion,
                  current.refreshState == .dispatched, current.refreshID == refreshID else { return false }
            guard try await !Self.endsLink(current, failure: failure, on: transaction) else {
                try await self.requireReauthorization(current, audit: dispatch.audit, on: transaction)
                return true
            }
            let refusedSince = current.refreshRefusedSince ?? (failure == .lost ? nil : Date())
            try await ProviderSQL.sql(transaction)
                .raw("""
                    UPDATE provider_connections SET refresh_state = 'ready', refresh_id = NULL, refresh_started_at = NULL,
                        refresh_refused_since = \(bind: refusedSince) WHERE id = \(bind: current.id)
                    """)
                .run()
            return false
        }
    }

    private func requireReauthorization(
        _ connection: ProviderConnection, audit: AuditEvent.Context, on transaction: any Database
    ) async throws {
        try await ProviderSQL.sql(transaction)
            .raw("""
                UPDATE provider_connections SET refresh_state = 'uncertain', status = 'reauthorization-required',
                    credential_envelope = NULL WHERE id = \(bind: connection.id)
                """)
            .run()
        try await AuditRepository.recordMutation(.init(
            context: audit,
            action: .providerCredentialUncertain,
            scope: .participantProvider(participantID: connection.participantID, registrationID: connection.registrationID),
            target: .init(id: connection.id, version: String(connection.credentialVersion))
        ), on: transaction)
    }
}
