// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension RecoveryProviderLink {
    struct History {
        private var latest: [UUID: RecoveryProviderLink] = [:]

        mutating func verify(
            _ result: RecoveryJournalResult, operation: RecoveryRestriction, audits: inout Set<UUID>
        ) throws {
            guard case .providerDisconnected(let effect) = result.outcome else {
                return
            }
            guard case .providerDisconnect(let link) = operation,
                  audits.insert(link.linkAuditID).inserted, audits.insert(effect.auditID).inserted else {
                throw RecoveryJournalError.invalidRecord
            }
            if let previous = latest.updateValue(link, forKey: link.connectionID) {
                guard previous.scope == link.scope, previous.principalID == link.principalID,
                      link.generation > previous.generation + 1 else { throw RecoveryJournalError.invalidRecord }
            }
        }
    }

    func restored(
        principal: RecoveryMembershipRuntime.PrincipalResolver, on transaction: any Database
    ) async throws -> Locked {
        let current = try await Self.lock(scope, actor: nil, principal: principal, on: transaction)
        guard try await current.capture(on: transaction, generation: generation) == self else { throw RecoveryGateError.mismatch }
        return current
    }
}


extension RecoveryMembershipReplay {
    func replayDisconnect(
        _ link: RecoveryProviderLink, _ effect: RecoveryProviderDisconnectEffect, apply: Bool, on transaction: any Database
    ) async throws {
        guard apply else {
            return
        }
        let connection = try await link.restored(principal: principal, on: transaction).connection
        guard connection.generation == link.generation, connection.status != .disconnected else { throw RecoveryGateError.mismatch }
        _ = try await ProviderConnectionService.applyDisconnect(
            connection, context: .init(actor: RecoveryProviderLink.replayActor, correlationID: effect.auditID), on: transaction
        )
    }

    /// Check every original or correlated audit. Only the last disconnect for each UUID determines the final row.
    func verifyProviderDisconnects(
        _ history: RecoveryJournal.History, sealedCut: UInt64, on transaction: any Database
    ) async throws {
        var disconnects: [UUID: Int64] = [:]
        for entry in history.entries {
            if case .providerDisconnected = entry.result?.outcome, case .providerDisconnect(let link) = entry.reservation.operation {
                disconnects[link.connectionID, default: 0] += 1
            }
        }
        for entry in history.entries.reversed() {
            guard let result = entry.result, case .providerDisconnected(let effect) = result.outcome,
                  case .providerDisconnect(let link) = entry.reservation.operation else {
                continue
            }
            try Task.checkCancellation()
            let current = try await link.restored(principal: principal, on: transaction)
            let connection = current.connection
            let local = try await RecoveryProviderLink.disconnectAudit(
                connection, owner: current.owner, on: transaction, expected: effect, allowOriginal: result.sequence <= sealedCut
            )
            try await verifyUnfinishedIntents(
                current,
                after: max(effect.effectiveAtMicroseconds, local.effectiveAtMicroseconds),
                checkpoint: result.sequence <= sealedCut,
                on: transaction
            )
            guard let count = disconnects.removeValue(forKey: connection.id) else {
                continue
            }
            try await current.verifyTransitions(disconnects: count, on: transaction)
            if connection.generation == effect.resultingGeneration {
                try await RecoveryProviderLink.requireDisconnected(connection, on: transaction)
            } else {
                guard result.sequence <= sealedCut, connection.generation > effect.resultingGeneration,
                      let verified = verifiedProviderLinks[connection.id] else { throw RecoveryGateError.mismatch }
                try await verified.verify(current, on: transaction)
            }
        }
    }
}


extension RecoveryProviderLink {
    /// Registration generation alone does not advance on disconnect. The participant lock serializes starts
    /// with every disconnect for this registration, including those for another account using the same registration.
    static func intentVersion(participant: UUID, registration: UUID, generation: Int64, on sql: any SQLDatabase) async throws -> String {
        let audits = try await sql.raw("""
            SELECT coalesce(string_agg(id::text, ',' ORDER BY id), '') AS ids FROM public.audit_events
            WHERE action = 'provider.connection.disconnected' AND participant_id = \(bind: participant)
                AND provider_registration_id = \(bind: registration)
            """)
            .first(decodingColumn: "ids", as: String.self)
        guard let audits else { throw RecoveryGateError.mismatch }
        return "\(generation):\(ProviderConnectionService.digest(audits))"
    }
}


extension RecoveryMembershipReplay {
    /// No new intent can originate during isolated replay. For a disconnect already in the checkpoint,
    /// require an immutable start after both the original cutoff and any local replay of that disconnect.
    private func verifyUnfinishedIntents(
        _ current: RecoveryProviderLink.Locked, after cutoff: Int64, checkpoint: Bool, on transaction: any Database
    ) async throws {
        let sql = try ProviderSQL.sql(transaction)
        let connection = current.connection
        let scope: SQLQueryString = """
            i.participant_id = \(bind: connection.participantID) AND i.registration_id = \(bind: connection.registrationID)
                AND i.status IN ('pending', 'dispatched')
            """
        guard let registration = try await sql.raw("""
            SELECT r.generation, r.approved FROM public.provider_link_intents i JOIN public.provider_registrations r ON r.id = i.registration_id
            WHERE \(scope) LIMIT 1
            """)
            .first() else {
            return
        }
        guard checkpoint, try registration.decode(column: "approved", as: Bool.self) else { throw RecoveryGateError.mismatch }
        let generation = try registration.decode(column: "generation", as: Int64.self)
        let version = try await RecoveryProviderLink.intentVersion(
            participant: connection.participantID, registration: connection.registrationID, generation: generation, on: sql
        )
        let lifetime = ProviderConnectionService.linkIntentLifetime
        guard try await sql.raw("""
            SELECT i.id FROM public.provider_link_intents i
            LEFT JOIN public.audit_events a ON a.target_id = i.id
                AND a.action IN ('provider.link.started', 'provider.link.dispatched', 'provider.credential.uncertain')
            WHERE \(scope) GROUP BY i.id
            HAVING i.connection_id IS NOT NULL OR i.verifier_envelope = '' OR i.registration_generation <> \(bind: generation)
                OR count(a.id) <> CASE WHEN i.status = 'pending' THEN 1 ELSE 2 END
                OR count(*) FILTER (WHERE a.action = 'provider.link.started' AND a.target_version = \(bind: version)) <> 1
                OR count(*) FILTER (WHERE a.action = 'provider.link.dispatched' AND a.target_version IS NULL)
                    <> CASE WHEN i.status = 'pending' THEN 0 ELSE 1 END
                OR NOT bool_and((a.scope_kind = 'participant_provider' AND a.outcome = 'succeeded'
                    AND a.participant_id = i.participant_id AND a.provider_registration_id = i.registration_id
                    AND a.actor_issuer = \(bind: RedactedSQLBind(value: current.owner.issuer))
                    AND a.actor_subject = \(bind: RedactedSQLBind(value: current.owner.subject))) IS TRUE)
                OR i.expires_at - \(bind: lifetime) * interval '1 second' <= \(timestamp(cutoff))
                OR i.expires_at - \(bind: lifetime) * interval '1 second' > min(a.occurred_at)
                OR i.expires_at <= max(a.occurred_at)
                OR (i.status = 'dispatched' AND max(a.occurred_at) FILTER (WHERE a.action = 'provider.link.started')
                    >= min(a.occurred_at) FILTER (WHERE a.action = 'provider.link.dispatched'))
            LIMIT 1
            """)
            .all().isEmpty else { throw RecoveryGateError.mismatch }
    }
}
