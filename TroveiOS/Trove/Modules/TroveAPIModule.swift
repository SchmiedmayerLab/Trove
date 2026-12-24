//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Grove
import GroveNotifications
import HTTPTypes
import OpenAPIRuntime
import OpenAPIURLSession
import TroveAPIClient
import TroveHealthKit


@MainActor
final class TroveAPIModule: Module, EnvironmentAccessible {
    @Dependency(KeycloakAccountService.self) private var keycloak
    @Dependency(Notifications.self) private var notifications

    let deliveryJournalGate = JournalGate()
    private(set) lazy var participantTaskReminders = reminderOverride ?? ParticipantTaskReminders(notifications: notifications)
    var taskRecoverySession: KeycloakSessionSnapshot?
    var taskRecoveryAttempts: [UUID: Set<String>] = [:]

    private let sessionLifecycle: KeycloakSessionLifecycle?
    private let applicationSupportOverride: URL?
    private let reminderOverride: ParticipantTaskReminders?
    private var isConfigured = false

    var sessionSnapshot: KeycloakSessionSnapshot? {
        if let sessionLifecycle {
            return sessionLifecycle.snapshot
        }
        return keycloak.sessionSnapshot
    }

    init(
        sessionLifecycle: KeycloakSessionLifecycle? = nil,
        applicationSupport: URL? = nil,
        reminders: ParticipantTaskReminders? = nil
    ) {
        self.sessionLifecycle = sessionLifecycle
        self.applicationSupportOverride = applicationSupport
        self.reminderOverride = reminders
    }

    func participantApplicationSupport(create: Bool = true) throws -> URL {
        if let applicationSupportOverride {
            return applicationSupportOverride
        }
        return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: create)
    }

    func configure() {
        isConfigured = true
    }

    func validateSession(_ snapshot: KeycloakSessionSnapshot) throws {
        if let sessionLifecycle {
            try sessionLifecycle.validate(snapshot)
        } else {
            try keycloak.validateSession(snapshot)
        }
    }

    func requireCollectionFence(for snapshot: KeycloakSessionSnapshot) throws -> ParticipantCollectionRefresh.SessionFence {
        try validateSession(snapshot)
        return sessionLifecycle?.collectionFence ?? keycloak.collectionFence
    }

    func requireConsentReauthentication(for session: KeycloakSessionSnapshot) throws {
        try keycloak.requireReauthentication(for: session)
    }

    /// Every client is bound to the session that initiated its work, including delayed requests.
    func requireClient(
        for snapshot: KeycloakSessionSnapshot, before end: Date? = nil, reauthenticateOnUnauthorized: Bool = false
    ) throws -> Client {
        guard isConfigured else {
            throw TroveAccountError.clientUnavailable
        }
        try validateSession(snapshot)
        let service = keycloak
        var middlewares: [any ClientMiddleware] = [
            EventBatchResponseLimit(),
            BearerAuthMiddleware(
                tokenProvider: { try await service.token(for: snapshot) },
                validateSession: { try await service.validateSession(snapshot) },
                onUnauthorized: {
                    if reauthenticateOnUnauthorized {
                        try await service.requireReauthentication(for: snapshot)
                    }
                }
            )
        ]
        if let end { middlewares.append(EnrollmentDeadline(end: end)) }
        return Client(
            serverURL: Config.apiBaseURL,
            configuration: .trove,
            transport: URLSessionTransport(),
            middlewares: middlewares
        )
    }

    /// Captures the current session once; middleware must never select a newer account's token.
    func requireClient() throws -> Client {
        guard isConfigured else {
            throw TroveAccountError.clientUnavailable
        }
        guard let snapshot = sessionSnapshot else {
            throw TroveAccountError.notSignedIn
        }
        return try requireClient(for: snapshot)
    }

    /// Refresh once at a foreground lifecycle boundary; bounded acquisition uses the retained result.
    func refreshCollectionPlans(journal: EventDeliveryJournal, for session: KeycloakSessionSnapshot) async throws {
        let client = try requireClient(for: session)
        _ = try await ParticipantCollectionRefresh.refresh(
            journal: journal,
            scope: .init(backend: Config.apiBaseURL.absoluteString, issuer: session.issuer.absoluteString, subject: session.subject),
            client: client,
            fence: keycloak.collectionFence,
            validateSession: { try await self.validateSession(session) }
        )
    }

    /// Reuses the existing session-bound transport; constructing a drainer does not enable collection.
    func makeDeliveryDrainer(journal: EventDeliveryJournal, for snapshot: KeycloakSessionSnapshot) throws -> EventDeliveryDrainer {
        let client = try requireClient(for: snapshot)
        let service = keycloak
        return try EventDeliveryDrainer(
            journal: journal,
            scope: .init(backend: Config.apiBaseURL.absoluteString, issuer: snapshot.issuer.absoluteString, subject: snapshot.subject),
            client: client,
            fence: service.collectionFence,
            limits: Config.collectionCapacity().admission,
            validateSession: { try await service.validateSession(snapshot) }
        )
    }

    /// Restores an existing setup using exactly the initiating account; never creates a replacement stream.
    func synchronizeSource(
        localID: UUID, journal: EventDeliveryJournal, for snapshot: KeycloakSessionSnapshot
    ) async throws -> EventDeliveryJournal.SourceSetup {
        let client = try requireClient(for: snapshot)
        let service = keycloak
        return try await SourceRegistration.synchronize(
            journal: journal,
            scope: .init(backend: Config.apiBaseURL.absoluteString, issuer: snapshot.issuer.absoluteString, subject: snapshot.subject),
            localID: localID,
            client: client,
            validateSession: { try await service.validateSession(snapshot) }
        )
    }

    /// Supplies local session validation; acquisition does not need an access token or network client.
    func makeHealthKitAcquisition(journal: EventDeliveryJournal, for snapshot: KeycloakSessionSnapshot) throws -> HealthKitAcquisition {
        try validateSession(snapshot)
        let service = keycloak
        return try HealthKitAcquisition(
            journal: journal,
            scope: .init(backend: Config.apiBaseURL.absoluteString, issuer: snapshot.issuer.absoluteString, subject: snapshot.subject),
            validateSession: { try await service.validateSession(snapshot) }
        )
    }
}


extension TroveAPIModule {
    enum ParticipantTasksError: LocalizedError {
        case invalidSnapshot
        case assignmentClosed
        case unavailableLanguage
        case rejected(status: Int)

        var errorDescription: String? {
            switch self {
            case .assignmentClosed:
                String(localized: "This task is closed. Return to Study Tasks to check for updates.")
            case .unavailableLanguage:
                String(localized: "This questionnaire is unavailable in the selected language.")
            case .invalidSnapshot, .rejected:
                nil
            }
        }
    }

    struct SavedTaskStudy: Codable, Identifiable, Equatable {
        let study: UUID
        let enrollment: UUID
        let title: String

        var id: UUID { enrollment }
    }

    struct ParticipantTaskSnapshot: Codable {
        let version: Int64
        var items: [Components.Schemas.ParticipantTaskOccurrence]
        var study: SavedTaskStudy?
        // A task fetch may commit only against the same local invalidation it started with.
        var refreshToken: UUID?
        var invalidatedForRevision: Int?

        /// A snapshot this version cannot decode counts as empty, so the next refresh replaces it and other studies are not
        /// affected. The study is kept, because recovery finds its saved responses through it.
        static func read(from file: URL) throws -> Self? {
            struct Identity: Decodable { let study: SavedTaskStudy }

            let bytes: Data
            do {
                bytes = try Data(contentsOf: file)
            } catch CocoaError.fileReadNoSuchFile {
                return nil
            }
            let decoder = JSONDecoder()
            if let snapshot = try? decoder.decode(Self.self, from: bytes) {
                return snapshot
            }
            return (try? decoder.decode(Identity.self, from: bytes)).map { Self(version: 0, items: [], study: $0.study) }
        }
    }

    /// Checks the exclusive deadline after token retrieval, just before an automatic request goes on the wire.
    private struct EnrollmentDeadline: ClientMiddleware {
        let end: Date

        func intercept(
            _ request: HTTPRequest,
            body: HTTPBody?,
            baseURL: URL,
            operationID: String,
            next: @Sendable @concurrent (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
        ) async throws -> (HTTPResponse, HTTPBody?) {
            try Task.checkCancellation()
            guard Date() < end else {
                throw TroveAPIModule.ParticipantTasksError.assignmentClosed
            }
            return try await next(request, body, baseURL)
        }
    }
}
