// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension RecoveryBrowserClose {
    enum AuditOrigin {
        case live, replay, checkpoint
    }

    struct History {
        private var sessions = Set<RecoveryBrowserSession>()
        private var transfers = Set<UUID>()

        mutating func verify(_ result: RecoveryJournalResult, operation: RecoveryRestriction, audits: inout Set<UUID>) throws {
            guard case .browserClosed(let effect) = result.outcome else {
                return
            }
            guard case .browserClose(let request) = operation, sessions.insert(request.browserSession).inserted,
                  audits.insert(effect.auditID).inserted, request.transfers.allSatisfy({ transfers.insert($0.id).inserted }) else {
                throw RecoveryJournalError.invalidRecord
            }
        }
    }

    func replay(
        _ result: RecoveryJournalResult, apply: Bool, recovery: RecoveryMembershipReplay, on transaction: any Database
    ) async throws {
        let verified = recovery.verifiedBrowserSessions[browserSession]
        if apply {
            guard case .browserClosed(let effect) = result.outcome else { throw RecoveryGateError.invalid }
            let sql = try Self.sql(transaction)
            try await browserSession.requireOpen(on: sql)
            let restored = try await Self.rows(browserSession, principalID: principalID, closing: result.binding, on: sql)
            try await verifyOwner(restored.first?.session, supplied: verified, principal: recovery.principal, on: transaction)
            guard restored.allSatisfy({ $0.state == $0.transfer.predecessor }) else { throw RecoveryGateError.mismatch }
            let byID = Dictionary(uniqueKeysWithValues: restored.map { ($0.transfer.id, $0.transfer) })
            for transfer in transfers {
                guard let row = byID[transfer.id] else { throw RecoveryGateError.missingTarget }
                guard row.matches(transfer), row.predecessor.canAdvance(to: transfer.predecessor) else { throw RecoveryGateError.mismatch }
            }
            // The checkpoint can also contain earlier live grants that had expired or settled before the close.
            try await Downloads.cancelSession(browserSession, on: sql)
            _ = try await audit(context: .init(actor: Self.replayActor, correlationID: effect.auditID), on: transaction)
        }
        try await verifyClosed(result, principal: recovery.principal, session: verified, origin: .replay, on: transaction)
    }

    @discardableResult
    private func verifyOwner(
        _ native: Downloads.Session?,
        supplied: Downloads.Session?,
        principal: RecoveryMembershipRuntime.PrincipalResolver,
        on transaction: any Database
    ) async throws -> Downloads.Session {
        guard let owner = native ?? supplied else { throw RecoveryGateError.missingTarget }
        guard owner.binding == browserSession, supplied == nil || supplied?.binding == browserSession,
              KeycloakClientPolicy.acceptsSessionID(owner.id), !owner.client.isEmpty,
              try await principal(owner.actor, transaction) == principalID else { throw RecoveryGateError.mismatch }
        return owner
    }

    func verifyClosed(
        _ result: RecoveryJournalResult,
        principal: RecoveryMembershipRuntime.PrincipalResolver,
        session: Downloads.Session?,
        origin: AuditOrigin,
        on transaction: any Database
    ) async throws {
        guard case .browserClosed(let effect) = result.outcome else { throw RecoveryGateError.mismatch }
        let sql = try Self.sql(transaction)
        guard try await sql.raw("""
            SELECT 1 FROM public.browser_export_session_fences
            WHERE session_key = \(bind: RedactedSQLBind(value: browserSession.key)) AND closed AND NOT EXISTS (
                SELECT FROM public.recovery_browser_transfers WHERE session_key = \(bind: RedactedSQLBind(value: browserSession.key))
                    AND delivery_id IS NOT NULL
            ) FOR UPDATE
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
        let rows = try await Self.rows(browserSession, principalID: principalID, closing: result.binding, on: sql)
        let owner = try await verifyOwner(rows.first?.session, supplied: session, principal: principal, on: transaction)
        let replayed = try await verifyAudit(effect, principal: principal, session: owner, origin: origin, on: transaction)
        let expected = Dictionary(uniqueKeysWithValues: transfers.map { ($0.id, $0) })
        for row in rows {
            guard !row.state.cancellable else { throw RecoveryGateError.mismatch }
            if let transfer = expected[row.transfer.id] {
                guard row.state == .cancelled, row.transfer.matches(transfer),
                      row.transfer.predecessor.compatible(with: transfer.predecessor, replayed: replayed) else {
                    throw RecoveryGateError.mismatch
                }
            }
        }
        let surviving = Set(rows.map { $0.transfer.id })
        for transfer in transfers where !surviving.contains(transfer.id) {
            guard origin != .live else { throw RecoveryGateError.missingTarget }
            try await verifyRetirement(transfer, result: result, replayed: replayed, on: sql)
        }
        if !transfers.isEmpty {
            guard try await sql.raw("""
                SELECT 1 FROM public.browser_export_transfers WHERE id IN (\(binds: transfers.map(\.id)))
                    AND session_key <> \(bind: RedactedSQLBind(value: browserSession.key)) LIMIT 1
                """)
                .all().isEmpty else { throw RecoveryGateError.mismatch }
        }
    }

    private func verifyRetirement(
        _ transfer: Transfer, result: RecoveryJournalResult, replayed: Bool, on sql: any SQLDatabase
    ) async throws {
        guard let epoch = Int64(exactly: result.binding.writerEpoch),
              let state = try await sql.raw("""
                SELECT b.authorized_state FROM public.recovery_browser_transfers b
                JOIN public.recovery_operations o ON o.operation_id = b.retirement_operation_id AND o.sealed
                    AND o.environment_id = b.environment_id AND o.generation = b.generation
                WHERE b.retired_from = 'cancelled' AND o.request = \(bind: try RecoveryJournalEncoding.encode(self))
                    AND o.operation_id = \(bind: result.operationID) AND o.outbox = \(bind: try RecoveryJournalEncoding.encode(result))
                    AND o.epoch = \(bind: epoch) AND b.epoch <= o.epoch AND b.epoch = \(bind: transfer.mintEpoch)
                    AND b.environment_id = \(bind: result.binding.environmentID) AND b.generation = \(bind: result.binding.datasetGeneration)
                    AND b.id = \(bind: transfer.id) AND b.session_key = \(bind: RedactedSQLBind(value: browserSession.key))
                    AND b.study_id = \(bind: transfer.studyID) AND b.export_id = \(bind: transfer.exportID)
                    AND b.attempt_id = \(bind: transfer.attemptID) AND b.principal_id = \(bind: principalID)
                    AND b.retired AND b.delivery_id IS NULL
                """)
                .first(decodingColumn: "authorized_state", as: String.self) else { throw RecoveryGateError.missingTarget }
        guard let authorized = Downloads.State(rawValue: state), authorized.compatible(with: transfer.predecessor, replayed: replayed) else {
            throw RecoveryGateError.mismatch
        }
    }

    private func verifyAudit(
        _ effect: RecoveryBrowserCloseEffect,
        principal: RecoveryMembershipRuntime.PrincipalResolver,
        session: Downloads.Session?,
        origin: AuditOrigin,
        on transaction: any Database
    ) async throws -> Bool {
        let sql = try Self.sql(transaction)
        let rows = try await sql.raw("""
            SELECT id, actor_issuer, actor_subject, executing_client_id, correlation_id, target_id, target_version, action, scope_kind, outcome,
                (extract(epoch FROM occurred_at) * 1000000)::bigint AS micros,
                NOT EXISTS (SELECT FROM public.browser_export_transfers t WHERE t.session_key = \(bind: RedactedSQLBind(value: browserSession.key))
                    AND (t.issuer, t.subject, t.client_id) IS DISTINCT FROM (a.actor_issuer, a.actor_subject, a.executing_client_id)) AS owns
            FROM public.audit_events a WHERE id = \(bind: effect.auditID) OR (action = 'export.browser.session.closed'
                AND (target_id = \(bind: browserSession.id) OR correlation_id = \(bind: effect.auditID))) LIMIT 2
            """)
            .all()
        guard rows.count == 1, let row = rows.first, try row.decode(column: "target_id", as: UUID.self) == browserSession.id,
              try row.decode(column: "scope_kind", as: String.self) == "platform",
              try row.decode(column: "outcome", as: String.self) == "succeeded",
              try row.decode(column: "target_version", as: String.self) == version,
              try row.decode(column: "action", as: String.self) == AuditEvent.Action.browserExportSessionClosed.rawValue else {
            throw RecoveryGateError.mismatch
        }
        let actor = try AuditActor(
            issuer: row.decode(column: "actor_issuer", as: String.self), subject: row.decode(column: "actor_subject", as: String.self)
        )
        let client = try row.decode(column: "executing_client_id", as: String?.self)
        let original = try row.decode(column: "id", as: UUID.self) == effect.auditID
        if original {
            guard origin != .replay, actor.issuer != Self.replayActor.issuer, actor == session?.actor, client == session?.client,
                  try row.decode(column: "owns", as: Bool.self),
                  try await principal(actor, transaction) == principalID,
                  try row.decode(column: "micros", as: Int64.self) == effect.effectiveAtMicroseconds else { throw RecoveryGateError.mismatch }
        } else {
            guard origin != .live, actor == Self.replayActor, client == nil,
                  try row.decode(column: "correlation_id", as: UUID.self) == effect.auditID else { throw RecoveryGateError.mismatch }
        }
        return !original
    }
}


extension StudyExportBrowserDownloads.State {
    fileprivate func compatible(with predecessor: Self, replayed: Bool) -> Bool {
        replayed ? canAdvance(to: predecessor) : self == predecessor
    }

    fileprivate func canAdvance(to state: Self) -> Bool {
        cancellable && (self == state || self == .awaiting || (self == .streaming && state == .ready))
    }
}


extension RecoveryMembershipReplay {
    func verifyBrowserReceipt(_ operation: RecoveryRestriction, result: RecoveryJournalResult, on transaction: any Database) async throws {
        guard case .browserClosed = result.outcome else {
            return
        }
        guard case .browserClose(let request) = operation else { throw RecoveryGateError.invalid }
        try await request.verifyClosed(
            result, principal: principal, session: verifiedBrowserSessions[request.browserSession], origin: .checkpoint, on: transaction
        )
    }
}
