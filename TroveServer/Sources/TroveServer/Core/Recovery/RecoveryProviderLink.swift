// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


struct RecoveryProviderDisconnectEffect: Codable, Equatable, Sendable {
    let resultingGeneration: Int64
    let state: ProviderConnection.Status
    let effectiveAtMicroseconds: Int64
    let auditID: UUID

    func validate() throws {
        guard resultingGeneration > 1, state == .disconnected,
              effectiveAtMicroseconds > 0, effectiveAtMicroseconds < 253_402_300_800_000_000 else {
            throw RecoveryJournalError.invalidRecord
        }
    }
}


/// A successful link owns one generation. Credential rotation does not create another authorization.
struct RecoveryProviderLink: Codable, Equatable, Sendable {
    struct Locked: Sendable {
        let connection: ProviderConnection
        let owner: AuditActor
        let principalID: UUID

        func capture(on transaction: any Database, generation: Int64? = nil) async throws -> RecoveryProviderLink {
            try await RecoveryProviderLink.capture(
                connection, owner: owner, principalID: principalID, on: transaction, generation: generation
            )
        }
    }

    static let replayActor = AuditActor(issuer: "urn:trove:recovery", subject: "provider-disconnect-replay")

    let connectionID: UUID
    let participantID: UUID
    let registrationID: UUID
    let sourceID: UUID
    let principalID: UUID
    let generation: Int64
    let linkAuditID: UUID

    var scope: RecoveryScopeID {
        .providerConnection(registration: registrationID, participant: participantID, source: sourceID, connection: connectionID)
    }

    var scopes: RecoveryJournalScopes { .init(read: Array(scope.ancestors), write: [scope]) }

    static func identify(_ id: UUID, actor: AuditActor, on database: any Database) async throws -> (RecoveryScopeID, Int64) {
        let sql = try ProviderSQL.sql(database)
        guard let row = try await sql.raw("""
            SELECT c.participant_id, c.registration_id, c.source_id, c.generation
            FROM public.provider_connections c JOIN public.participants p ON p.id = c.participant_id
            WHERE c.id = \(bind: id) AND p.identity_provider_issuer = \(bind: RedactedSQLBind(value: actor.issuer))
                AND p.identity_provider_id = \(bind: RedactedSQLBind(value: actor.subject))
            """)
            .first() else { throw ProviderFailure.fenced }
        let key = try RecoveryScopeID.providerConnection(
            registration: row.decode(column: "registration_id", as: UUID.self),
            participant: row.decode(column: "participant_id", as: UUID.self),
            source: row.decode(column: "source_id", as: UUID.self),
            connection: id
        )
        return try (key, row.decode(column: "generation", as: Int64.self))
    }

    /// Check the native owner and server source under the participant lock, including during fenced replay without an effect gate.
    static func lock(
        _ scope: RecoveryScopeID, actor: AuditActor?, principal: RecoveryMembershipRuntime.PrincipalResolver, on transaction: any Database
    ) async throws -> Locked {
        guard case let .providerConnection(registration, participant, source, id) = scope else { throw RecoveryGateError.invalid }
        let owner = try await ConsentRepository(database: transaction).lockParticipant(id: participant, on: transaction)
        let identity = AuditActor(issuer: owner.identityProviderIssuer, subject: owner.identityProviderId)
        guard actor == nil || identity == actor else { throw ProviderFailure.fenced }
        let sql = try ProviderSQL.sql(transaction)
        guard let row = try await sql.raw("""
            SELECT c.* FROM public.provider_connections c
            JOIN public.source_bindings s ON s.id = c.source_id AND s.participant_id = c.participant_id
            JOIN public.provider_registrations r ON r.id = c.registration_id
            WHERE c.id = \(bind: id) AND c.participant_id = \(bind: participant) AND c.registration_id = \(bind: registration)
                AND c.source_id = \(bind: source) AND s.kind = 'server-worker' AND s.repository_kind = r.configuration::jsonb->>'provider'
                AND (r.configuration::jsonb->>'id')::uuid = r.id FOR UPDATE OF c FOR SHARE OF s, r
            """)
            .first() else { throw RecoveryGateError.mismatch }
        return try await Locked(connection: ProviderConnection(row: row), owner: identity, principalID: principal(identity, transaction))
    }

    /// A link and a disconnect each consume a distinct generation. Reject conflicting, duplicate and future transitions.
    private static func transition(
        _ connection: ProviderConnection, generation: Int64, action: AuditEvent.Action, on transaction: any Database
    ) async throws -> any SQLRow {
        let sql = try ProviderSQL.sql(transaction)
        let rows = try await sql.raw("""
            SELECT id, action, participant_id, provider_registration_id, target_version, actor_issuer, actor_subject,
                correlation_id, scope_kind, outcome, (extract(epoch FROM occurred_at) * 1000000)::bigint AS micros
            FROM public.audit_events WHERE target_id = \(bind: connection.id)
                AND action IN ('provider.link.completed', 'provider.connection.disconnected')
                AND CASE WHEN target_version ~ '^[1-9][0-9]*$' THEN
                    target_version = \(bind: String(generation)) OR target_version::numeric > \(bind: connection.generation)
                    ELSE true END
            LIMIT 2
            """)
            .all()
        guard rows.count == 1, let row = rows.first,
              try row.decode(column: "action", as: String.self) == action.rawValue,
              try row.decode(column: "target_version", as: String?.self) == String(generation),
              try row.decode(column: "participant_id", as: UUID?.self) == connection.participantID,
              try row.decode(column: "provider_registration_id", as: UUID?.self) == connection.registrationID,
              try row.decode(column: "scope_kind", as: String.self) == "participant_provider",
              try row.decode(column: "outcome", as: String.self) == "succeeded" else { throw RecoveryGateError.mismatch }
        return row
    }

    private static func actor(_ row: any SQLRow) throws -> AuditActor {
        try .init(issuer: row.decode(column: "actor_issuer", as: String.self), subject: row.decode(column: "actor_subject", as: String.self))
    }

    static func capture(
        _ connection: ProviderConnection, owner: AuditActor, principalID: UUID, on transaction: any Database, generation: Int64? = nil
    ) async throws -> Self {
        let version = generation ?? connection.generation
        let row = try await transition(connection, generation: version, action: .providerLinkCompleted, on: transaction)
        guard version <= connection.generation, try actor(row) == owner else { throw RecoveryGateError.mismatch }
        return try .init(
            connectionID: connection.id,
            participantID: connection.participantID,
            registrationID: connection.registrationID,
            sourceID: connection.sourceID,
            principalID: principalID,
            generation: version,
            linkAuditID: row.decode(column: "id", as: UUID.self)
        )
    }

    static func requireDisconnected(_ connection: ProviderConnection, on transaction: any Database) async throws {
        let sql = try ProviderSQL.sql(transaction)
        guard connection.generation > 1, connection.status == .disconnected, connection.credentialEnvelope == nil,
              connection.refreshState == .ready, connection.refreshID == nil,
              try await sql.raw("""
                  SELECT 1 FROM public.provider_checkpoints WHERE connection_id = \(bind: connection.id)
                      AND (status NOT IN ('complete', 'blocked') OR lease_id IS NOT NULL OR lease_until IS NOT NULL) LIMIT 1
                  """)
                  .all().isEmpty else { throw RecoveryGateError.mismatch }
    }

    static func disconnectAudit(
        _ connection: ProviderConnection,
        owner: AuditActor,
        on transaction: any Database,
        expected: RecoveryProviderDisconnectEffect? = nil,
        allowOriginal: Bool = true
    ) async throws -> RecoveryProviderDisconnectEffect {
        let version = expected?.resultingGeneration ?? connection.generation
        let row = try await transition(connection, generation: version, action: .providerConnectionDisconnected, on: transaction)
        let author = try actor(row)
        let replay = author == replayActor
        guard version <= connection.generation, replay || (allowOriginal && author == owner) else { throw RecoveryGateError.mismatch }
        let effect = try RecoveryProviderDisconnectEffect(
            resultingGeneration: version,
            state: .disconnected,
            effectiveAtMicroseconds: row.decode(column: "micros", as: Int64.self),
            auditID: row.decode(column: replay ? "correlation_id" : "id", as: UUID.self)
        )
        if let expected {
            guard expected.auditID == effect.auditID, replay || effect == expected else { throw RecoveryGateError.mismatch }
            let sql = try ProviderSQL.sql(transaction)
            guard try await sql.raw("""
                SELECT id FROM public.audit_events WHERE id = \(bind: expected.auditID)
                    OR (correlation_id = \(bind: expected.auditID) AND actor_issuer = 'urn:trove:recovery') LIMIT 2
                """)
                .all().count == 1 else { throw RecoveryGateError.mismatch }
        }
        return effect
    }

    func validate() throws {
        guard generation > 0, generation < Int64.max else { throw RecoveryJournalError.invalidRecord }
    }
}
