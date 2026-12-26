//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import TroveAPIClient


/// Runs the independent steps of one collection pass, such as the plan refresh, each data source and the upload.
/// A failed step does not skip the ones after it, and the pass reports its first failure.
/// Cancellation and a closed session still end the pass at once.
@MainActor
final class CollectionSteps {
    private let isolating: Bool
    private let checkSession: @MainActor () throws -> Void
    private var failure: (any Error)?

    /// - Parameter isolating: Whether a failure leaves the remaining steps running; an action the participant waits for reports it at once.
    init(isolating: Bool, checkSession: @escaping @MainActor () throws -> Void) {
        self.isolating = isolating
        self.checkSession = checkSession
    }

    @discardableResult
    func run<Result>(_ step: @MainActor () async throws -> Result) async throws -> Result? {
        do {
            return try await step()
        } catch {
            try checkSession()
            guard isolating, !(error is CancellationError) else {
                throw error
            }
            failure = failure ?? error
            return nil
        }
    }

    /// Collects, then uploads what the journal holds, also when a part of the collection failed.
    func collect<Result>(
        in journal: EventDeliveryJournal,
        uploading: Bool,
        _ collection: @MainActor () async throws -> Result,
        upload: @MainActor () async throws -> Void
    ) async throws -> Result? {
        let result = try await run(collection)
        try checkSession()
        // Both adapters stage into one journal before its one shared upload/recovery pass.
        if uploading {
            try await run(upload)
            _ = try await journal.pruneDelivered()
            try await journal.removeWithdrawnRecords()
        }
        try finish()
        return result
    }

    private func finish() throws {
        if let failure { throw failure }
    }
}
