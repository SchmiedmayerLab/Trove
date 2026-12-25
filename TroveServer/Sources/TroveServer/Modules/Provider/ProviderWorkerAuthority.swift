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


/// Deployment-configured worker identity. Participant claims never construct this value.
struct ProviderWorkerIdentity: Sendable {
    let issuer: String
    let clientID: String
    let applicationRevision: String?

    func audit(participantID: UUID, on database: any Database) async throws -> AuditEvent.Context {
        guard !issuer.isEmpty, issuer.utf8.count <= 2048, !clientID.isEmpty, clientID.utf8.count <= 255,
              let row = try await ProviderSQL.sql(database)
                .raw("""
                SELECT identity_provider_issuer, identity_provider_id FROM participants WHERE id = \(bind: participantID)
                """)
                .first() else { throw ProviderFailure.invalidConfiguration }
        return try .init(
            actor: .init(issuer: issuer, subject: clientID),
            initiator: .init(
                issuer: row.decode(column: "identity_provider_issuer", as: String.self),
                subject: row.decode(column: "identity_provider_id", as: String.self)
            ),
            executingClientID: clientID,
            applicationRevision: applicationRevision
        )
    }
}


/// A server-held dispatch fence, not a bearer capability returned through HTTP.
struct ProviderWorkerAuthority: Sendable {
    struct Authorized: Sendable {
        let registrationID: UUID
        let connection: ProviderConnection
        let source: SourceBinding
        let audit: AuditEvent.Context
        /// The current demands within the windows and the cutoff of the checkpoint.
        let demands: [ProviderDemand]
        /// Every current demand of the connection.
        let current: [ProviderDemand]
    }

    static let leaseDuration: TimeInterval = 300

    let participantID: UUID
    let connectionID: UUID
    let registrationID: UUID
    let registrationGeneration: Int64
    let connectionGeneration: Int64
    let checkpointID: UUID
    let checkpointGeneration: Int64
    let leaseID: UUID
    let worker: ProviderWorkerIdentity

    /// Extends the lease while a page is validated, which can take longer than one lease. A lost lease stays lost.
    func renewLease(on database: any Database) async throws {
        let now = Date()
        let renewed = try await ProviderSQL.sql(database)
            .raw("""
                UPDATE provider_checkpoints SET lease_until = \(bind: now.addingTimeInterval(Self.leaseDuration))
                WHERE id = \(bind: checkpointID) AND generation = \(bind: checkpointGeneration) AND lease_id = \(bind: leaseID)
                    AND lease_until > \(bind: now) RETURNING id
                """)
            .first()
        guard renewed != nil else { throw ProviderFailure.fenced }
    }

    func lock(on database: any Database, now: Date = Date()) async throws -> Authorized {
        try await ProviderSQL.lockParticipant(participantID, on: database)
        let approved = try await ProviderRegistrationStore.requireApproved(registrationID, on: database, lock: true)
        let connection = try await ProviderSQL.connection(connectionID, on: database)
        guard approved.generation == registrationGeneration,
              connection.participantID == participantID, connection.registrationID == registrationID,
              connection.generation == connectionGeneration, connection.status != .disconnected else { throw ProviderFailure.fenced }
        let sql = try ProviderSQL.sql(database)
        guard let checkpoint = try await sql.raw("""
            SELECT * FROM provider_checkpoints WHERE id = \(bind: checkpointID) AND connection_id = \(bind: connectionID)
                AND generation = \(bind: checkpointGeneration)
                AND lease_id = \(bind: leaseID) AND lease_until > \(bind: now) AND status IN ('fetching', 'staged')
            """)
            .first(),
              try checkpoint.decode(column: "id", as: UUID.self) == checkpointID,
              let row = try await sql.raw("SELECT * FROM source_bindings WHERE id = \(bind: connection.sourceID)").first() else {
            throw ProviderFailure.fenced
        }
        let retained = try checkpoint.decode(column: "status", as: String.self) == "staged"
        guard retained || connection.status == .active else { throw ProviderFailure.fenced }
        let source = try SourceBinding(row: row)
        guard source.participantID == participantID,
              source.kind == .serverWorker, source.revokedAt == nil,
              source.repositoryKind == approved.configuration.provider.repositoryKind else { throw ProviderFailure.fenced }
        let queryAsOf = try checkpoint.decode(column: "query_as_of", as: Date.self)
        let current = try await ProviderDemandStore.load(
            participantID: participantID, registration: approved.configuration, now: now, on: database
        )
        let demands = try ProviderCheckpoint(row: checkpoint).coverage.intersecting(current).map { demand in
            var bounded = demand
            bounded.asOf = min(demand.asOf, queryAsOf)
            return bounded
        }
        guard !demands.isEmpty else { throw ProviderFailure.scopeLost }
        return try await Authorized(
            registrationID: registrationID,
            connection: connection,
            source: source,
            audit: worker.audit(participantID: participantID, on: database),
            demands: demands,
            current: current
        )
    }
}
