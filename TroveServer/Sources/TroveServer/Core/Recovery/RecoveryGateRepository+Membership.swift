// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit


extension RecoveryGateRepository {
    /// Discover the exclusive pending team operation before an ordinary effect could reject its retry.
    /// This is internal discovery only. Registration/decision still verify the exact canonical operation under locks.
    func pendingMembership(in team: UUID) async throws -> RecoveryGateRecord? {
        try await pending(kind: 0, scope: team)
    }

    func pendingStudy(_ study: UUID) async throws -> RecoveryGateRecord? {
        try await pending(kind: 1, scope: study)
    }

    func pendingWithdrawal(_ enrollment: UUID) async throws -> RecoveryGateRecord? {
        try await pending(kind: 2, scope: enrollment)
    }

    func pendingProviderDisconnect(_ id: UUID) async throws -> RecoveryGateRecord? {
        try await pending(kind: 8, scope: id)
    }

    func pendingBrowserClose(_ session: RecoveryBrowserSession) async throws -> RecoveryGateRecord? {
        let key = RecoveryScopeID.browserSession(session).lockIdentity
        return try await pending(kind: key.kind, scope: key.id, namespace: key.namespace)
    }

    func pendingArtifact(_ id: UUID) async throws -> RecoveryGateRecord? {
        try await pending(kind: 6, scope: id)
    }

    func pendingSourceRetirement(_ scope: RecoveryScopeID) async throws -> RecoveryGateRecord? {
        let key = scope.lockIdentity
        guard key.kind == 4 || key.kind == 5 else { throw RecoveryGateError.invalid }
        return try await pending(kind: key.kind, scope: key.id, namespace: key.namespace)
    }

    private func pending(kind: Int, scope: UUID, namespace: UUID? = nil) async throws -> RecoveryGateRecord? {
        let id = try await transaction { _, sql in
            try await sql.raw("""
                SELECT o.operation_id FROM public.recovery_pending p
                JOIN public.recovery_operations o USING (operation_id)
                JOIN public.recovery_environment e USING (environment_id, generation, epoch)
                WHERE p.scope_kind = \(bind: kind) AND p.writing AND p.scope_id = \(bind: scope)
                    AND p.scope_namespace = \(bind: namespace ?? scope) AND NOT o.sealed
                    AND e.active AND e.environment_id = \(bind: writer.environmentID)
                    AND e.generation = \(bind: writer.datasetGeneration) AND e.epoch = \(bind: databaseEpoch)
                """)
                .first(decodingColumn: "operation_id", as: UUID.self)
        }
        guard let id else {
            return nil
        }
        return try await record(id)
    }

    /// A stale registration may have acquired a candidate already. Prefer that slot over the next
    /// sequence suggested by the confirmed tip. Dispatch still validates the complete binding under lock.
    func nextMembershipSequence(for operation: UUID, minimum: UInt64) async throws -> UInt64 {
        try await transaction { _, sql in
            let row = try await sql.raw("""
                SELECT (SELECT candidate FROM public.recovery_operations WHERE operation_id = \(bind: operation)
                    AND environment_id = \(bind: writer.environmentID) AND generation = \(bind: writer.datasetGeneration)
                    AND epoch = \(bind: databaseEpoch)) AS existing, MAX(o.candidate) AS confirmed
                FROM public.recovery_operations o
                JOIN public.recovery_environment e USING (environment_id, generation, epoch)
                WHERE e.active AND e.environment_id = \(bind: writer.environmentID)
                    AND e.generation = \(bind: writer.datasetGeneration) AND e.epoch = \(bind: databaseEpoch)
                    AND o.winner = o.reservation
                """)
                .first()
            if let existing = try row?.decode(column: "existing", as: Int64?.self) {
                guard let sequence = UInt64(exactly: existing), sequence >= minimum else { throw RecoveryGateError.mismatch }
                return sequence
            }
            let latest = try row?.decode(column: "confirmed", as: Int64?.self) ?? 0
            guard latest >= 0, latest < Int64.max else { throw RecoveryGateError.invalid }
            return max(minimum, UInt64(latest) + 1)
        }
    }
}
