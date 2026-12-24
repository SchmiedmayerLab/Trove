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


/// Operational scheduling state never grants access to clinical data; ingestion rechecks its own authority under locks.
struct ProviderWorkerStore: Sendable {
    /// One due checkpoint. A connection without a feed has no checkpoint yet.
    struct Work: Sendable, Equatable {
        let purpose: ProviderCheckpoint.Purpose
        let connectionID: UUID
        let checkpointID: UUID?
    }

    /// Every fourth dispatch offers history first, so that current data cannot starve it.
    static let historyShare = 4
    /// Every sixtieth dispatch offers the renewal of an idle link first, so that data requests cannot starve it.
    static let renewalShare = 60

    let database: any Database
    let registrationIDs: Set<UUID>
    let minimumDispatchInterval: TimeInterval

    /// Reads due checkpoints without a lock. A pass that can still continue goes first, because its offset
    /// expires. A pass that has to start again waits its turn. Then the feed that has waited longest follows, so under load the
    /// interval grows equally for every connection. History alternates between connections, newest first.
    func due(_ purpose: ProviderCheckpoint.Purpose, provider: ConnectedProvider, now: Date) async throws -> [Work] {
        guard !registrationIDs.isEmpty else {
            return []
        }
        let connections: SQLQueryString = """
            provider_connections c JOIN provider_registrations r ON r.id = c.registration_id JOIN source_bindings s ON s.id = c.source_id
            """
        let selected: SQLQueryString = """
            r.approved = \(bind: true) AND c.status <> 'disconnected' AND s.repository_kind = \(bind: provider.repositoryKind.rawValue)
            AND c.registration_id IN (\(binds: registrationIDs.sorted { $0.uuidString < $1.uuidString }))
            """
        let isDue: SQLQueryString = "p.next_attempt <= \(bind: now) AND (p.lease_until IS NULL OR p.lease_until <= \(bind: now))"
        let query: SQLQueryString = switch purpose {
        case .changes: """
            SELECT c.id AS connection_id, p.id AS checkpoint_id FROM \(connections)
            LEFT JOIN provider_checkpoints p ON p.connection_id = c.id AND p.purpose = 'changes'
            WHERE \(selected) AND (p.id IS NULL OR (\(isDue)))
            ORDER BY CASE WHEN p.continue_until > \(bind: now) THEN 0 ELSE 1 END, COALESCE(p.next_attempt, c.created_at), c.id LIMIT 32
            """
        case .history: """
            SELECT c.id AS connection_id, p.id AS checkpoint_id FROM \(connections)
            JOIN provider_checkpoints p ON p.connection_id = c.id AND p.purpose = 'history'
            WHERE \(selected) AND \(isDue) AND p.status NOT IN ('complete', 'abandoned')
                AND (p.status = 'staged' OR (c.status = 'active' AND c.refresh_state <> 'uncertain'))
            ORDER BY c.last_attempt, c.id, p.measured_before DESC LIMIT 32
            """
        }
        return try await ProviderSQL.sql(database).raw(query).all().map {
            try .init(
                purpose: purpose,
                connectionID: $0.decode(column: "connection_id", as: UUID.self),
                checkpointID: $0.decode(column: "checkpoint_id", as: UUID?.self)
            )
        }
    }

    /// The idle link that has waited longest for a new token. A link in use is refreshed all the time and never comes due.
    func dueRenewal(provider: ConnectedProvider, now: Date) async throws -> UUID? {
        guard !registrationIDs.isEmpty else {
            return nil
        }
        return try await ProviderSQL.sql(database)
            .raw("""
                SELECT c.id FROM provider_connections c JOIN provider_registrations r ON r.id = c.registration_id
                JOIN source_bindings s ON s.id = c.source_id
                WHERE r.approved = \(bind: true) AND s.repository_kind = \(bind: provider.repositoryKind.rawValue)
                    AND c.registration_id IN (\(binds: registrationIDs.sorted { $0.uuidString < $1.uuidString }))
                    AND c.status = 'active' AND c.refresh_state <> 'uncertain' AND c.renew_after <= \(bind: now)
                ORDER BY c.renew_after, c.id LIMIT 1
                """)
            .first()?
            .decode(column: "id", as: UUID.self)
    }

    /// A committed provider-wide slot spans processes. Losing a process can waste a slot, never multiply it.
    /// Returns the number of the slot, or nil while the provider's budget is closed.
    func claim(_ provider: ConnectedProvider, now: Date) async throws -> Int64? {
        guard minimumDispatchInterval.isFinite, (1...3600).contains(minimumDispatchInterval) else {
            throw ProviderFailure.invalidConfiguration
        }
        return try await ProviderSQL.sql(database)
            .raw("""
                UPDATE provider_dispatch_budgets SET not_before = \(bind: now.addingTimeInterval(minimumDispatchInterval)), slot = slot + 1
                WHERE provider = \(bind: provider.rawValue) AND not_before <= \(bind: now) RETURNING slot
                """)
            .first()?
            .decode(column: "slot", as: Int64.self)
    }

    /// The provider's request limit applies to the whole application, so one refusal pauses every connection.
    func hold(_ provider: ConnectedProvider, until date: Date, now: Date) async throws {
        let date = min(date, now.addingTimeInterval(3600))
        try await ProviderSQL.sql(database)
            .raw("""
                UPDATE provider_dispatch_budgets SET not_before = \(bind: date) WHERE provider = \(bind: provider.rawValue) AND not_before < \(bind: date)
                """)
            .run()
    }
}
