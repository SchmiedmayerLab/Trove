//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import GroveFHIRContract
import GroveProviderFHIR
import SQLKit


extension ProviderIngestionService {
    private struct Lease {
        let id: UUID
        let generation: Int64
        let acquiredAt: Date
        /// Each page retains the facts of its first attempt.
        let facts: ProviderAcquisitionFacts
    }

    /// Locks the connection of one due checkpoint, checks it again and leases it. Returns nil when it needs no request.
    func prepare(_ checkpointID: UUID, connectionID: UUID, now: Date) async throws -> Dispatch? {
        let initial = try await ProviderSQL.connection(connectionID, on: database)
        return try await database.transaction { transaction in
            try await ProviderSQL.lockParticipant(initial.participantID, on: transaction)
            let approved = try await ProviderRegistrationStore.requireApproved(initial.registrationID, on: transaction, lock: true)
            let connection = try await ProviderSQL.connection(connectionID, on: transaction)
            let store = try ProviderCheckpointStore(connectionID: connectionID, sql: ProviderSQL.sql(transaction))
            let checkpoint = try await store.checkpoint(checkpointID)
            guard approved.configuration.provider == self.client.provider, connection.status != .disconnected,
                  checkpoint.nextAttempt <= now, checkpoint.leaseUntil.map({ $0 <= now }) ?? true else { return nil }
            let demands = try await ProviderDemandStore.load(
                participantID: connection.participantID, registration: approved.configuration, now: now, on: transaction
            )
            .filter { self.client.qualifiedSourceTokens.contains($0.sourceToken) }
            guard let selected = try await self.select(checkpoint, connection: connection, demands: demands, store: store, now: now) else {
                return nil
            }
            return try await self.dispatch(
                checkpoint: selected, connection: connection, approved: approved, demands: demands, now: now, on: transaction
            )
        }
    }

    /// Settles a checkpoint that needs no request, and starts a pass again that cannot continue.
    private func select(
        _ checkpoint: ProviderCheckpoint, connection: ProviderConnection, demands: [ProviderDemand], store: ProviderCheckpointStore, now: Date
    ) async throws -> ProviderCheckpoint? {
        let isFeed = checkpoint.purpose == .changes
        // First of all, so that a window that returns after any of these checks counts as new and gets its history.
        try await store.drop(except: demands)
        guard !demands.isEmpty else {
            if isFeed {
                try await store.clear(checkpoint, now: now)
            } else {
                try await store.abandon(checkpoint, now: now)
            }
            return nil
        }
        let carried = try await store.feed()?.coverage ?? .init()
        guard try isFeed || !checkpoint.coverage.serving(carried).selections.isEmpty else {
            try await store.abandon(checkpoint, now: now)
            return nil
        }
        let isDemanded = try !checkpoint.coverage.intersecting(demands).isEmpty
        if checkpoint.status == .staged, isDemanded {
            // A staged page needs no credentials to finish.
            return checkpoint
        }
        let continues = isDemanded && checkpoint.continueUntil.map { now < $0 } ?? false
        if checkpoint.status == .staged || (checkpoint.cursor != nil && !continues) {
            try await ProviderCheckpointStore.restart("id = \(bind: checkpoint.id)", now: now, on: store.sql, keepsFailure: true)
        }
        guard connection.canCollect else {
            try await store.postpone(checkpoint, now: now)
            return nil
        }
        let restarted = try await store.checkpoint(checkpoint.id)
        guard restarted.beginsPass else {
            return restarted
        }
        try await store.begin(restarted, demands: demands, provider: client.provider, now: now)
        return try await store.checkpoint(checkpoint.id)
    }

    // This transaction binds the exact connection, registration, checkpoint and acquired page.
    // swiftlint:disable:next function_parameter_count
    private func dispatch(
        checkpoint: ProviderCheckpoint,
        connection: ProviderConnection,
        approved: ProviderRegistrationStore.Approved,
        demands: [ProviderDemand],
        now: Date,
        on transaction: any Database
    ) async throws -> Dispatch {
        let lease = try await lease(checkpoint, now: now, on: transaction)
        let authority = ProviderWorkerAuthority(
            participantID: connection.participantID,
            connectionID: connection.id,
            registrationID: connection.registrationID,
            registrationGeneration: approved.generation,
            connectionGeneration: connection.generation,
            checkpointID: checkpoint.id,
            checkpointGeneration: lease.generation,
            leaseID: lease.id,
            worker: self.worker
        )
        let authorized = try await authority.lock(on: transaction, now: now)
        let producer = try await producer(facts: lease.facts, source: authorized.source, on: transaction)
        let scope = try await ProviderGlobalScopeStore.scope(
            provider: approved.configuration.provider, connection: connection, source: authorized.source, on: transaction
        )
        let target = AuditEvent.Target(id: checkpoint.id, version: String(lease.generation))
        try await recordDispatch(connection, target: target, audit: authorized.audit, now: now, on: transaction)
        return Dispatch(
            authority: authority,
            request: .init(
                registration: approved.configuration,
                query: try checkpoint.query,
                cursor: checkpoint.cursor,
                resumeFrom: checkpoint.resumeFrom,
                acquiredAt: lease.acquiredAt,
                queryAsOf: checkpoint.queryAsOf,
                conversions: .init(
                    database: database, authority: authority, producer: producer, scope: scope, facts: lease.facts, acquiredAt: lease.acquiredAt
                ),
                demands: authorized.demands,
                producer: producer,
                scope: scope
            ),
            pageSequence: checkpoint.pageSequence,
            staged: checkpoint.status == .staged
        )
    }

    private func lease(
        _ checkpoint: ProviderCheckpoint, now: Date, on transaction: any Database
    ) async throws -> Lease {
        guard checkpoint.generation < Int64.max else { throw ProviderFailure.capacityExceeded }
        let id = UUID(), generation = checkpoint.generation + 1
        let acquiredAt = checkpoint.acquiredAt ?? now
        let facts = checkpoint.acquisitionFacts ?? self.facts
        let request: SQLQueryString = checkpoint.status == .staged ? "status = 'staged'" : "status = 'fetching', continue_until = NULL"
        try await ProviderSQL.sql(transaction)
            .raw("""
                UPDATE provider_checkpoints SET generation = \(bind: generation), lease_id = \(bind: id),
                    lease_until = \(bind: max(now, Date()).addingTimeInterval(ProviderWorkerAuthority.leaseDuration)), acquired_at = \(bind: acquiredAt),
                    acquisition_facts = \(bind: try ProviderSQL.encode(facts, maximumBytes: 16_384)),
                    \(request) WHERE id = \(bind: checkpoint.id)
                """)
            .run()
        return Lease(id: id, generation: generation, acquiredAt: acquiredAt, facts: facts)
    }

    private func recordDispatch(
        _ connection: ProviderConnection, target: AuditEvent.Target, audit: AuditEvent.Context, now: Date, on transaction: any Database
    ) async throws {
        try await ProviderSQL.sql(transaction)
            .raw("UPDATE provider_connections SET last_attempt = \(bind: now) WHERE id = \(bind: connection.id)")
            .run()
        try await AuditRepository.recordMutation(.init(
            context: audit,
            action: .providerFetchDispatched,
            scope: .participantProvider(participantID: connection.participantID, registrationID: connection.registrationID),
            target: target
        ), on: transaction)
    }

    private func producer(
        facts: ProviderAcquisitionFacts, source: SourceBinding, on transaction: any Database
    ) async throws -> ExchangeProducer {
        let identity = try await SourceIdentityKeyStore(keyring: keyring).recover(
            sourceID: source.id, participantID: source.participantID, on: transaction
        )
        return try facts.producer(source: source, identity: identity)
    }
}
