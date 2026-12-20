// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension StudyExportBrowserDownloads {
    @TaskLocal static var waitForReleasePoll: @Sendable () async throws -> Void = {
        try await Task.sleep(for: .milliseconds(250))
    }

    private static func lockSettlement(_ transfer: Redemption, on sql: any SQLDatabase) async throws {
        let binding = transfer.session.binding
        guard try await sql.raw("""
            SELECT scope_id FROM public.recovery_scopes WHERE scope_kind = 11 AND scope_id = \(bind: binding.id)
                AND scope_namespace = \(bind: binding.namespace) FOR SHARE
            """)
            .all().count == 1, try await sql.raw("""
                SELECT closed FROM public.browser_export_session_fences WHERE session_key = \(bind: RedactedSQLBind(value: binding.key))
                    AND NOT closed FOR SHARE
                """)
                .all().count == 1 else { throw RecoveryGateError.mismatch }
        guard try await sql.raw("SELECT id FROM public.browser_export_transfers WHERE id = \(bind: transfer.id) FOR UPDATE")
            .all().count == 1 else { throw RecoveryGateError.missingTarget }
    }

    /// A stream carries the original authority through every callback, including error handling.
    private func stream<Value: Sendable>(
        _ expected: Redemption,
        perform: @escaping @Sendable (State, RecoveryGateScopes?, any SQLDatabase) async throws -> Value
    ) async throws -> Value {
        guard expected.writer == writer else { throw RecoveryGateError.mismatch }
        return try await database.transaction { database in
            let sql = try await Self.transactionSQL(database)
            let gate = admission(expected.session, target: expected.target)
            let scopes = try await gate.begin(on: sql)
            // Inactive sessions keep the native accepted-release contract. Close cancels every earlier phase.
            let open = try await Self.lockOpen(expected.session, on: sql)
            guard open || writer == nil else { throw CancellationError() }
            let (current, progress) = try await load(
                expected.target, id: expected.id, session: expected.session, scopes: scopes, on: sql
            )
            guard open || progress.state == .released else { throw CancellationError() }
            guard current == expected else { throw RecoveryGateError.mismatch }
            let value = try await perform(progress.state, scopes, sql)
            try await gate.finish(scopes, on: sql)
            return value
        }
    }

    func checkStreaming(_ transfer: Redemption) async throws {
        try Task.checkCancellation()
        try await stream(transfer) { state, scopes, sql in
            guard state == .streaming, transfer.tokenExpiry > Date() else { throw CancellationError() }
            try await authorize(transfer, scopes: scopes, state: state, on: sql)
        }
    }

    /// Commit the dispatch before any authorization callback can hand bytes to the transport.
    /// A failed or abandoned write leaves its marker for independent quiescence verification.
    func beginDelivery(
        _ transfer: Redemption, phase: State, count: Int, authorizeSegment: @Sendable () async throws -> Void
    ) async throws -> UUID {
        guard count > 0, let total = Int64(exactly: transfer.descriptor.byteCount), phase == .released || phase == .streaming else {
            throw RecoveryGateError.invalid
        }
        let delivery = UUID()
        try await stream(transfer) { state, scopes, sql in
            guard state == phase, transfer.tokenExpiry > Date() else { throw CancellationError() }
            try await authorize(transfer, scopes: scopes, state: state, on: sql)
            if writer != nil {
                guard try await sql.raw("""
                    UPDATE public.recovery_browser_transfers SET delivery_id = \(bind: delivery), delivery_count = \(bind: count)
                    WHERE id = \(bind: transfer.id) AND delivery_id IS NULL AND NOT retired
                        AND confirmed_bytes + \(bind: count) <= \(bind: total)
                        AND (confirmed_bytes + \(bind: count) = \(bind: total)) = \(bind: phase == .released) RETURNING id
                    """)
                    .all().count == 1 else { throw RecoveryGateError.pending }
            }
        }
        do {
            try await verifySession(transfer.session)
            try await authorizeSegment()
            try await verifySession(transfer.session)
            try await stream(transfer) { state, scopes, sql in
                guard state == phase, transfer.tokenExpiry > Date() else { throw CancellationError() }
                try await authorize(transfer, scopes: scopes, state: state, on: sql)
                if writer != nil {
                    guard try await sql.raw("""
                        SELECT id FROM public.recovery_browser_transfers WHERE id = \(bind: transfer.id)
                            AND delivery_id = \(bind: delivery) AND delivery_count = \(bind: count) AND NOT retired
                        """)
                        .all().count == 1 else { throw RecoveryGateError.mismatch }
                }
            }
            try Task.checkCancellation()
            return delivery
        } catch {
            // No chunk has escaped this call.
            try await settle(delivery, transfer: transfer, count: count, phase: phase, written: false)
            throw error
        }
    }

    /// Settlement can run while the scope is pending. It can only clear this writer's exact dispatch.
    private func settle(_ delivery: UUID, transfer: Redemption, count: Int, phase: State, written: Bool) async throws {
        guard transfer.writer == writer else { throw RecoveryGateError.mismatch }
        guard case .active(let runtime) = configuration.recovery else {
            return
        }
        let gates = runtime.gates
        try await gates.transaction { _, sql in
            guard try await sql.raw("""
                SELECT singleton FROM public.recovery_environment WHERE active AND environment_id = \(bind: gates.writer.environmentID)
                    AND generation = \(bind: gates.writer.datasetGeneration) AND epoch = \(bind: try gates.databaseEpoch) FOR SHARE
                """)
                .all().count == 1 else { throw RecoveryGateError.inactive }
            try await Self.lockSettlement(transfer, on: sql)
            guard let bytes = try await sql.raw("""
                UPDATE public.recovery_browser_transfers b SET delivery_id = NULL, delivery_count = NULL,
                    confirmed_bytes = b.confirmed_bytes + CASE WHEN \(bind: written) THEN b.delivery_count ELSE 0 END
                FROM public.browser_export_transfers t
                WHERE b.id = \(bind: transfer.id) AND b.delivery_id = \(bind: delivery) AND b.epoch = \(bind: try gates.databaseEpoch)
                    AND b.environment_id = \(bind: gates.writer.environmentID) AND b.generation = \(bind: gates.writer.datasetGeneration)
                    AND b.session_key = \(bind: RedactedSQLBind(value: transfer.session.key)) AND b.study_id = \(bind: transfer.target.study)
                    AND b.export_id = \(bind: transfer.target.export) AND b.attempt_id = \(bind: transfer.descriptor.scope.attemptID)
                    AND b.delivery_count = \(bind: count) AND b.authorized_state = \(bind: phase.rawValue) AND NOT b.retired
                    AND (b.id, b.session_key, b.study_id, b.export_id, b.descriptor_digest, b.confirmed_bytes, b.authorized_state)
                        = (t.id, t.session_key, t.study_id, t.export_id, sha256(t.descriptor), t.bytes_sent, t.state)
                RETURNING b.confirmed_bytes
                """)
                .first(decodingColumn: "confirmed_bytes", as: Int64.self) else { throw RecoveryGateError.mismatch }
            if written {
                try await sql.raw("UPDATE browser_export_transfers SET bytes_sent = \(bind: bytes) WHERE id = \(bind: transfer.id)").run()
            }
        }
    }

    func acknowledged(_ delivery: UUID, transfer: Redemption, count: Int, tail: Bool) async throws {
        if writer != nil {
            try await settle(delivery, transfer: transfer, count: count, phase: tail ? .released : .streaming, written: true)
            return
        }
        try await stream(transfer) { state, scopes, sql in
            guard state == (tail ? .released : .streaming), count > 0,
                  let total = Int64(exactly: transfer.descriptor.byteCount) else { throw CancellationError() }
            try await authorize(transfer, scopes: scopes, state: state, on: sql)
            guard try await sql.raw("""
                UPDATE browser_export_transfers SET bytes_sent = bytes_sent + \(bind: count)
                WHERE id = \(bind: transfer.id) AND expires_at > \(Self.now(on: sql))
                    AND bytes_sent + \(bind: count) <= \(bind: total)
                    AND (bytes_sent + \(bind: count) = \(bind: total)) = \(bind: tail) RETURNING id
                """)
                .all().count == 1 else { throw CancellationError() }
        }
    }

    func ready(_ transfer: Redemption) async throws {
        guard transfer.writer == writer else { throw RecoveryGateError.mismatch }
        if writer != nil { try await verifySession(transfer.session) }
        try await stream(transfer) { state, scopes, sql in
            guard state == .streaming else { throw CancellationError() }
            try await authorize(transfer, scopes: scopes, state: .ready, on: sql)
            let now = Self.now(on: sql)
            guard try await sql.raw("""
                UPDATE browser_export_transfers SET state = 'ready', expires_at = \(now) + \(bind: configuration.idleSeconds)
                WHERE id = \(bind: transfer.id) AND expires_at > \(now) AND token_expires_at > \(now) RETURNING id
                """)
                .all().count == 1 else { throw CancellationError() }
        }
    }

    func waitForRelease(_ transfer: Redemption) async throws {
        try await ready(transfer)
        while true {
            try Task.checkCancellation()
            let phase = try await stream(transfer) { state, scopes, sql in
                guard transfer.tokenExpiry > Date() else { throw CancellationError() }
                try await authorize(transfer, scopes: scopes, state: state, on: sql)
                return state
            }
            switch phase {
            case .released: return
            case .ready: try await Self.waitForReleasePoll()
            default: throw CancellationError()
            }
        }
    }

    func fail(_ transfer: Redemption) async {
        try? await stream(transfer) { state, scopes, sql in
            guard state == .streaming || state == .ready else {
                return
            }
            try await authorize(transfer, scopes: scopes, state: .failed, on: sql)
            try await sql.raw("UPDATE browser_export_transfers SET state = 'failed' WHERE id = \(bind: transfer.id)").run()
        }
    }
}
