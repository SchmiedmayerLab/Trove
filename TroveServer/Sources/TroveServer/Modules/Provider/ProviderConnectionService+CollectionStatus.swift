//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit


extension ProviderConnectionService {
    /// The last outcome of the connection's change feed, which covers every source of the account.
    struct Attempt: Sendable, Equatable {
        enum Outcome: String, Sendable {
            case waiting
            case accepted
            case noCurrentDemand = "no-current-demand"
            case transientFailure = "transient-failure"
            case capacityExceeded = "capacity-exceeded"
            case sourceFailure = "source-failure"
            case authorizationChanged = "authorization-changed"
        }

        let outcome: Outcome
        let nextAttempt: Date

        init(outcome: Outcome, nextAttempt: Date) {
            self.outcome = outcome
            self.nextAttempt = nextAttempt
        }

        init(_ feed: ProviderCheckpoint) {
            nextAttempt = feed.nextAttempt
            outcome = switch feed.failureKind {
            case .transient: .transientFailure
            case .capacity: .capacityExceeded
            case .source: .sourceFailure
            case .authority: .authorizationChanged
            case nil where feed.coverage.selections.isEmpty: .noCurrentDemand
            case nil: feed.acceptedThrough == nil ? .waiting : .accepted
            }
        }
    }

    static func attempt(connectionID: UUID, on database: any Database) async throws -> Attempt? {
        try await ProviderCheckpointStore(connectionID: connectionID, sql: ProviderSQL.sql(database)).feed().map(Attempt.init)
    }

    /// What is accepted for the participant's current consents: current data and the history before it are separate facts.
    static func progress(
        _ connection: ProviderConnection, on database: any Database, now: Date = Date()
    ) async throws -> (acceptedThrough: Date?, history: ProviderHistoryState?)? {
        do {
            guard database.inTransaction else {
                return try await database.transaction { try await readProgress(connection, now: now, on: $0) }
            }
            return try await readProgress(connection, now: now, on: database)
        } catch is ProviderFailure {
            return nil
        } catch is ServerError {
            // The consents cannot be resolved at this moment. The connection itself is still reported.
            return nil
        }
    }

    private static func readProgress(
        _ connection: ProviderConnection, now: Date, on database: any Database
    ) async throws -> (acceptedThrough: Date?, history: ProviderHistoryState?) {
        let sql = try ProviderSQL.sql(database)
        try await ProviderSQL.lockParticipant(connection.participantID, on: database)
        guard let row = try await sql.raw("""
            SELECT configuration FROM provider_registrations WHERE id = \(bind: connection.registrationID)
            """)
            .first() else { throw ProviderFailure.fenced }
        let registration: ProviderRegistration = try ProviderSQL.decode(row.decode(column: "configuration", as: String.self))
        let demands = try await ProviderDemandStore.load(
            participantID: connection.participantID, registration: registration, now: now, on: database
        )
        let store = ProviderCheckpointStore(connectionID: connection.id, sql: sql)
        let history = try await store.history(demands)
        // Nothing loads or retries until the participant connects or authorizes again.
        return (try await store.acceptedThrough(demands), connection.canCollect || history == .complete ? history : nil)
    }
}
