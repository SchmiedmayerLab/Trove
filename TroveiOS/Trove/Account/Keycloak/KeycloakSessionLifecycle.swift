//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Observation
import TroveAPIClient


struct KeycloakSessionSnapshot: Hashable, Sendable {
    let generation: UUID
    let issuer: URL
    let subject: String
}


/// Preserves the initiating session across Grove's subject-only storage interface.
/// This value can reject a request; it must never select the account or credentials.
enum KeycloakSessionScope {
    @TaskLocal static var expected: KeycloakSessionSnapshot?
}


/// Rejects late authentication completions without applying them to a newer session.
@MainActor
@Observable
final class KeycloakSessionLifecycle {
    enum Restoration: Equatable {
        case pending
        case unavailable
        case restored(KeycloakSessionSnapshot)
    }

    private(set) var restoration: Restoration = .pending
    private(set) var generation = UUID()
    @ObservationIgnored private(set) var collectionFence = ParticipantCollectionRefresh.SessionFence()
    private(set) var snapshot: KeycloakSessionSnapshot? {
        willSet {
            collectionFence.invalidate()
            collectionFence = .init()
        }
    }

    @ObservationIgnored var cancelAuthorization: (() -> Void)?

    @discardableResult
    func invalidate() -> UUID {
        snapshot = nil
        generation = UUID()
        restoration = .unavailable
        let cancel = cancelAuthorization
        cancelAuthorization = nil
        cancel?()
        return generation
    }

    func requireGeneration(_ expected: UUID) throws {
        guard generation == expected else { throw CancellationError() }
    }

    func validate(_ expected: KeycloakSessionSnapshot) throws {
        guard snapshot == expected else { throw CancellationError() }
    }

    func install(subject: String, issuer: URL, for expected: UUID, restoring: Bool = false) throws {
        try requireGeneration(expected)
        guard !restoring || restoration == .pending else { throw CancellationError() }
        guard !subject.isEmpty else { throw KeycloakAccountError.missingIDToken }
        let installed = KeycloakSessionSnapshot(generation: expected, issuer: issuer, subject: subject)
        cancelAuthorization = nil
        snapshot = installed
        restoration = restoring ? .restored(installed) : .unavailable
    }

    func finishRestorationWithoutSession(for expected: UUID) {
        if generation == expected, restoration == .pending {
            restoration = .unavailable
        }
    }

    func perform<Value>(for expected: UUID, _ operation: @MainActor () async throws -> Value) async throws -> Value {
        try requireGeneration(expected)
        try Task.checkCancellation()
        do {
            let value = try await operation()
            try requireGeneration(expected)
            try Task.checkCancellation()
            return value
        } catch {
            // A stale failure must not clear credentials or publish errors for a new account.
            try requireGeneration(expected)
            try Task.checkCancellation()
            throw error
        }
    }
}
