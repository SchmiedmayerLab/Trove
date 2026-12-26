//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIClient


extension TroveAPIModule {
    func savedCollections(for session: KeycloakSessionSnapshot) async throws -> [ParticipantCollectionState.Collection] {
        try await deliveryJournalGate.withAccess {
            try validateSession(session)
            let scope = EventDeliveryJournal.Scope(
                backend: Config.apiBaseURL.absoluteString, issuer: session.issuer.absoluteString, subject: session.subject
            )
            let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            let collections = try await HealthDataStorage.collections(scope: scope, root: root)
            try validateSession(session)
            return collections
        }
    }

    /// Registers this device's push token with the initiating account so the server can request a plan refresh.
    func registerNotificationDevice(token: String, for session: KeycloakSessionSnapshot) async throws {
        let client = try requireClient(for: session)
        let response = try await client.registerParticipantNotificationDevice(.init(body: .json(.init(deviceToken: token))))
        try validateSession(session)
        guard case .noContent = response else { throw TroveAccountError.clientUnavailable }
    }

    func stoppedEnrollments(for session: KeycloakSessionSnapshot) async throws -> Set<String> {
        try await deliveryJournalGate.withAccess {
            try validateSession(session)
            let scope = EventDeliveryJournal.Scope(
                backend: Config.apiBaseURL.absoluteString, issuer: session.issuer.absoluteString, subject: session.subject
            )
            let root = try participantApplicationSupport()
            let stopped = try await HealthDataStorage.stoppedEnrollments(scope: scope, root: root)
            try validateSession(session)
            return Set(stopped.map { $0.uuidString.lowercased() })
        }
    }

    /// Persist withdrawal intent before sending HTTP, including on a device that has not set up collection.
    /// The shared journal gate orders the stop with native collection and participant task delivery.
    @discardableResult
    func stopCollection(enrollmentId: String, for session: KeycloakSessionSnapshot) async throws -> ParticipantCollectionSnapshot? {
        let snapshot = try await deliveryJournalGate.withAccess {
            try Task.checkCancellation()
            let fence = try requireCollectionFence(for: session)
            guard let id = UUID(uuidString: enrollmentId) else { throw ParticipantCollectionSnapshot.CollectionError.invalidPlan }
            let scope = EventDeliveryJournal.Scope(
                backend: Config.apiBaseURL.absoluteString, issuer: session.issuer.absoluteString, subject: session.subject
            )
            let root = try participantApplicationSupport()
            let snapshot = try await HealthDataStorage.stopCollection(for: id, scope: scope, root: root, fence: fence)
            try validateSession(session)
            return snapshot
        }
        Task { try? await reconcileParticipantTaskReminders(for: session) }
        return snapshot
    }
}
