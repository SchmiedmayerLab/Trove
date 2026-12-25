//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
@testable import TroveServer


extension ProviderIngestionService {
    /// One connection's due work, current data first, without the provider's dispatch budget.
    private func due(_ connectionID: UUID, now: Date) async throws -> [ProviderWorkerStore.Work] {
        let connection = try await ProviderSQL.connection(connectionID, on: database)
        let store = ProviderWorkerStore(database: database, registrationIDs: [connection.registrationID], minimumDispatchInterval: 1)
        let changes = try await store.due(.changes, provider: client.provider, now: now)
        let history = try await store.due(.history, provider: client.provider, now: now)
        return (changes + history).filter { $0.connectionID == connectionID }
    }

    /// Performs the first due work that needs anything. Returns false when the connection is up to date.
    func run(connectionID: UUID, now: Date = Date()) async throws -> Bool {
        for work in try await due(connectionID, now: now) {
            guard try await perform(work, now: now) else { continue }
            return true
        }
        return false
    }

    /// Leases the first due checkpoint, as a process does that stops before its request returns.
    func prepare(connectionID: UUID, now: Date = Date()) async throws -> Dispatch? {
        guard let work = try await due(connectionID, now: now).first else {
            return nil
        }
        let checkpointID: UUID
        if let id = work.checkpointID {
            checkpointID = id
        } else {
            checkpointID = try await database.transaction {
                try await ProviderCheckpointStore(connectionID: connectionID, sql: ProviderSQL.sql($0)).ensureFeed(now: now)
            }
        }
        return try await prepare(checkpointID, connectionID: connectionID, now: now)
    }
}
