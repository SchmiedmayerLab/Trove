// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension ArtifactStore {
    struct JournaledCleanupClaim: Sendable {
        let writer: RecoveryJournalBinding
        let request: RecoveryArtifactDiscard
        let reference: ArtifactReference
        let result: RecoveryJournalResult
        let lease: Int64
        let previousDelete: Int64?
    }

    private enum DispatchSettlement: Sendable {
        case acknowledged(Date)
        case notSubmitted
        case reconciled(RecoveryArtifactCleanupQuiescence)
    }

    /// Limit both examined candidates and dispatched objects. The private cursor advances even past blocked scopes.
    func cleanupJournaled(
        limit: Int, now: Date, auditContext: AuditEvent.Context, runtime: RecoveryMembershipRuntime
    ) async throws -> ArtifactCleanupReport {
        var report = ArtifactCleanupReport()
        var dispatched = 0
        var examined = 0
        let scanLimit = limit * 4
        while dispatched < limit, examined < scanLimit {
            let size = min(limit - dispatched, scanLimit - examined)
            var page = try await nextCleanupPage(limit: size, now: now, runtime: runtime)
            if page.isEmpty, examined == 0 {
                // The previous sweep finished at the end of the ordering. Resume once from its reset cursor.
                page = try await nextCleanupPage(limit: size, now: now, runtime: runtime)
            }
            guard !page.isEmpty else { break }
            examined += page.count
            for id in page {
                do {
                    guard let candidate = try await StoredArtifact.find(id, on: runtime.gates.database) else {
                        throw RecoveryGateError.missingTarget
                    }
                    if let claim = try await claimJournaled(candidate.reference(), now: now, auditContext: auditContext, runtime: runtime) {
                        dispatched += 1
                        try await dispatchJournaled(claim, now: now, runtime: runtime)
                        report.deleted += 1
                    }
                } catch {
                    try Task.checkCancellation()
                    report.failed += 1
                }
            }
        }
        return report
    }

    private func nextCleanupPage(limit: Int, now: Date, runtime: RecoveryMembershipRuntime) async throws -> [UUID] {
        let gates = runtime.gates
        return try await gates.transaction { _, sql in
            // Match the environment transition's lock order. This short cursor transaction holds no artifact scopes.
            guard try await sql.raw("SELECT singleton FROM public.recovery_writer_attempts WHERE singleton FOR UPDATE NOWAIT").all().count == 1,
                  try await sql.raw("""
                    SELECT singleton FROM public.recovery_environment WHERE active AND environment_id = \(bind: gates.writer.environmentID)
                        AND generation = \(bind: gates.writer.datasetGeneration) AND epoch = \(bind: gates.databaseEpoch) FOR SHARE NOWAIT
                    """)
                    .all().count == 1 else { throw RecoveryGateError.inactive }
            try await sql.raw("SET LOCAL row_security = off").run()
            let rows = try await sql.raw("""
                WITH candidates AS (
                    SELECT stored_artifacts.id, CASE WHEN pending.expired THEN expires_at ELSE cleanup_after END AS due
                    FROM public.stored_artifacts CROSS JOIN LATERAL (
                        SELECT expires_at <= \(bind: now) AND EXISTS (
                            SELECT FROM public.recovery_pending WHERE scope_kind = 6 AND scope_id = stored_artifacts.id AND writing
                        ) AS expired
                    ) pending
                    WHERE pending.expired OR (cleanup_after <= \(bind: now) AND state <> 'retained'
                        AND \(RecoveryArtifactDiscard.noReferences(qualified: true)) AND NOT EXISTS (
                            SELECT FROM public.recording_transfer_receipts WHERE artifact_id = stored_artifacts.id AND expires_at > \(bind: now)
                        ))
                    UNION ALL
                    SELECT p.scope_id, TIMESTAMPTZ 'epoch' FROM public.recovery_pending p
                    WHERE p.scope_kind = 6 AND p.writing AND NOT EXISTS (SELECT FROM public.stored_artifacts a WHERE a.id = p.scope_id)
                ), page AS MATERIALIZED (
                    SELECT id, due FROM candidates CROSS JOIN public.recovery_writer_attempts c WHERE c.singleton
                        AND (c.artifact_scan_after IS NULL OR (due, id) > (c.artifact_scan_after, c.artifact_scan_id))
                    ORDER BY due, id LIMIT \(bind: limit)
                ), advanced AS (
                    UPDATE public.recovery_writer_attempts SET
                        (artifact_scan_after, artifact_scan_id) = (SELECT due, id FROM page ORDER BY due DESC, id DESC LIMIT 1)
                    WHERE singleton RETURNING singleton
                )
                SELECT id FROM page CROSS JOIN advanced ORDER BY due, id
                """)
                .all()
            return try rows.map { try $0.decode(column: "id", as: UUID.self) }
        }
    }

    func claimJournaled(
        _ reference: ArtifactReference, now: Date, auditContext: AuditEvent.Context, runtime: RecoveryMembershipRuntime
    ) async throws -> JournaledCleanupClaim? {
        try await RecoveryArtifactDiscard.schedule(reference, declarationID: nil, now: now, context: auditContext, runtime: runtime) { _ in }
        let gates = runtime.gates
        let request = try await RecoveryArtifactDiscard.capture(reference, declarationID: nil, on: gates.database)
        return try await gates.effect(RecoveryGateScopes(journal: request.scopes)) { transaction in
            guard let row = try await request.lockedArtifact(on: transaction), row.state == .discarding,
                  let sql = transaction as? any SQLDatabase else {
                return nil
            }
            let receipt = try await request.requireSealed(row, runtime: runtime, on: sql)
            // Cleanup can settle an abandoned attempt, but its dispatch must retain the original sealed declaration and scopes.
            guard case .artifactDiscard(let sealedRequest) = receipt.operation.request,
                  sealedRequest.scopes == request.scopes, receipt.operation.scopes.journal == request.scopes else {
                throw RecoveryGateError.mismatch
            }
            guard let result = receipt.outbox,
                  try await sql.raw("""
                    SELECT operation_id FROM public.recovery_operations WHERE operation_id = \(bind: result.operationID)
                        AND cleanup_dispatch_id IS NULL
                    """)
                    .all().count == 1 else { throw RecoveryGateError.pending }
            guard try await self.fenceCleanup(row, now: now, on: transaction, journaled: true) else {
                return nil
            }
            guard let timing = try await sql.raw("""
                SELECT (extract(epoch FROM cleanup_after) * 1000000)::bigint AS lease,
                    (extract(epoch FROM last_deleted_at) * 1000000)::bigint AS previous_delete
                FROM public.stored_artifacts WHERE id = \(bind: reference.id)
                """)
                .first() else { throw RecoveryGateError.mismatch }
            return try JournaledCleanupClaim(
                writer: gates.writer,
                request: sealedRequest,
                reference: row.reference(),
                result: result,
                lease: timing.decode(column: "lease", as: Int64.self),
                previousDelete: timing.decode(column: "previous_delete", as: Int64?.self)
            )
        }
    }

    /// A committed dispatch token fences the writer until the exact request is acknowledged or independently reconciled.
    func dispatchJournaled(_ claim: JournaledCleanupClaim, now: Date, runtime: RecoveryMembershipRuntime) async throws {
        try Task.checkCancellation()
        let dispatch = try RecoveryArtifactCleanupDispatch(id: UUID(), claim: claim)
        do {
            try await Self.beginDispatch(claim, dispatch: dispatch, runtime: runtime)
        } catch RecoveryGateError.inactive {
            throw RecoveryGateError.inactive
        } catch RecoveryGateError.pending {
            throw RecoveryGateError.pending
        } catch RecoveryGateError.mismatch {
            throw RecoveryGateError.mismatch
        } catch {
            // No external callback was entered. Only this exact token can be cancelled after an ambiguous admission response.
            let operationError = error
            do {
                try await Task { try await Self.settleDispatch(claim, dispatch: dispatch, settlement: .notSubmitted, runtime: runtime) }.value
            } catch {
                throw RecoveryGateDispatchCleanupError(operationError: operationError, cleanupError: error)
            }
            throw operationError
        }
        do {
            try Task.checkCancellation()
        } catch {
            let operationError = error
            do {
                try await Task { try await Self.settleDispatch(claim, dispatch: dispatch, settlement: .notSubmitted, runtime: runtime) }.value
            } catch {
                throw RecoveryGateDispatchCleanupError(operationError: operationError, cleanupError: error)
            }
            throw operationError
        }
        // Once entered, a throwing transport callback cannot prove that storage stopped processing the request.
        // Keep the committed token even on cancellation, timeout or an error returned after deletion.
        try await storage.delete(key: claim.reference.key)
        // A successful callback is acknowledged even if the caller was subsequently cancelled.
        try await Task { try await Self.settleDispatch(claim, dispatch: dispatch, settlement: .acknowledged(now), runtime: runtime) }.value
    }
}


extension ArtifactStore {
    static func beginDispatch(
        _ claim: JournaledCleanupClaim, dispatch: RecoveryArtifactCleanupDispatch, runtime: RecoveryMembershipRuntime
    ) async throws {
        let gates = runtime.gates
        guard try dispatch == RecoveryArtifactCleanupDispatch(id: dispatch.id, claim: claim) else { throw RecoveryGateError.mismatch }
        try await gates.effect(RecoveryGateScopes(journal: claim.request.scopes)) { transaction in
            let sql = try await Self.validateClaim(claim, runtime: runtime, on: transaction)
            guard try await sql.raw("""
                UPDATE public.recovery_operations SET cleanup_dispatch_id = \(bind: dispatch.id), cleanup_dispatch_epoch = \(bind: gates.databaseEpoch),
                    cleanup_dispatch_claim = \(bind: RecoveryJournalEncoding.encode(dispatch))
                    WHERE operation_id = \(bind: claim.result.operationID) AND cleanup_dispatch_id IS NULL AND sealed
                        AND retired_artifact_id = \(bind: claim.reference.id) AND outbox = \(bind: RecoveryJournalEncoding.encode(claim.result))
                        AND EXISTS (SELECT FROM public.stored_artifacts WHERE id = \(bind: claim.reference.id) AND cleanup_after > clock_timestamp())
                RETURNING operation_id
                """)
                .all().count == 1 else { throw RecoveryGateError.pending }
        }
    }

    /// Discover durable dispatches after a lost process. The trusted operator can page the private identifiers without the old caller.
    static func pendingJournaledDispatches(
        runtime: RecoveryMembershipRuntime, after: UUID? = nil, limit: Int = 100
    ) async throws -> [UUID] {
        guard (1...100).contains(limit) else { throw RecoveryGateError.invalid }
        let gates = runtime.gates
        return try await gates.transaction { _, sql in
            try await requireCurrentWriter(runtime, on: sql)
            try await sql.raw("SET LOCAL row_security = off").run()
            let rows = try await sql.raw("""
                SELECT retired_artifact_id FROM public.recovery_operations WHERE cleanup_dispatch_id IS NOT NULL
                    AND environment_id = \(bind: gates.writer.environmentID) AND generation = \(bind: gates.writer.datasetGeneration)
                    AND (\(bind: after)::uuid IS NULL OR retired_artifact_id > \(bind: after)::uuid)
                ORDER BY retired_artifact_id LIMIT \(bind: limit)
                """)
                .all()
            return try rows.map { try $0.decode(column: "retired_artifact_id", as: UUID.self) }
        }
    }

    /// Operator-only, with an independently configured authority. No storage writes are issued by reconciliation.
    static func reconcileJournaledDispatch(
        artifactID: UUID, runtime: RecoveryMembershipRuntime, authority: any RecoveryArtifactCleanupAuthority
    ) async throws {
        let gates = runtime.gates
        let (claim, dispatch) = try await gates.transaction { transaction, sql in
            try await requireCurrentWriter(runtime, on: sql)
            try await sql.raw("SET LOCAL row_security = off").run()
            guard let record = try await gates.retiredArtifact(artifactID, on: sql), case .artifactDiscard(let request) = record.operation.request,
                  let result = record.outbox, let artifact = try await request.lockedArtifact(on: transaction),
                  let marker = try await sql.raw("""
                    SELECT cleanup_dispatch_id, cleanup_dispatch_claim FROM public.recovery_operations
                    WHERE operation_id = \(bind: result.operationID) AND cleanup_dispatch_epoch = \(bind: gates.databaseEpoch)
                        AND cleanup_dispatch_id IS NOT NULL
                    """)
                    .first() else { throw RecoveryGateError.missingTarget }
            let dispatch = try RecoveryJournalEncoding.decode(
                RecoveryArtifactCleanupDispatch.self, from: marker.decode(column: "cleanup_dispatch_claim", as: Data.self)
            )
            guard try dispatch.id == marker.decode(column: "cleanup_dispatch_id", as: UUID.self) else { throw RecoveryGateError.mismatch }
            let claim = try JournaledCleanupClaim(
                writer: gates.writer,
                request: request,
                reference: artifact.reference(),
                result: result,
                lease: dispatch.lease,
                previousDelete: dispatch.previousDelete
            )
            guard try dispatch == RecoveryArtifactCleanupDispatch(id: dispatch.id, claim: claim) else { throw RecoveryGateError.mismatch }
            _ = try await Self.validateClaim(claim, runtime: runtime, on: transaction)
            return (claim, dispatch)
        }
        // The authority independently authorizes the operator and verifies quiescence of this exact dispatch outside SQL locks.
        let evidence = try await authority.authorizeAndVerifyQuiescence(of: dispatch)
        guard evidence.dispatch == dispatch, evidence.evidenceDigest.count == 32 else { throw RecoveryGateError.mismatch }
        try await settleDispatch(claim, dispatch: dispatch, settlement: .reconciled(evidence), runtime: runtime)
    }

    private static func requireCurrentWriter(_ runtime: RecoveryMembershipRuntime, on sql: any SQLDatabase) async throws {
        let gates = runtime.gates
        guard try await sql.raw("""
            SELECT singleton FROM public.recovery_environment WHERE active AND environment_id = \(bind: gates.writer.environmentID)
                AND generation = \(bind: gates.writer.datasetGeneration) AND epoch = \(bind: gates.databaseEpoch) FOR SHARE
            """)
            .all().count == 1 else { throw RecoveryGateError.inactive }
    }

    private static func settleDispatch(
        _ claim: JournaledCleanupClaim, dispatch: RecoveryArtifactCleanupDispatch, settlement: DispatchSettlement, runtime: RecoveryMembershipRuntime
    ) async throws {
        let gates = runtime.gates
        // A pending ancestor restriction cannot block settlement of an already admitted, irreversible discard.
        try await gates.transaction { transaction, connection in
            try await requireCurrentWriter(runtime, on: connection)
            let sql = try await Self.validateClaim(claim, runtime: runtime, on: transaction)
            guard try await sql.raw("""
                UPDATE public.recovery_operations SET cleanup_dispatch_id = NULL, cleanup_dispatch_epoch = NULL, cleanup_dispatch_claim = NULL
                    WHERE operation_id = \(bind: claim.result.operationID) AND cleanup_dispatch_id = \(bind: dispatch.id)
                        AND cleanup_dispatch_epoch = \(bind: gates.databaseEpoch) AND sealed
                        AND cleanup_dispatch_claim = \(bind: RecoveryJournalEncoding.encode(dispatch))
                        AND retired_artifact_id = \(bind: claim.reference.id) AND outbox = \(bind: RecoveryJournalEncoding.encode(claim.result))
                    RETURNING operation_id
                """)
                .all().count == 1 else { throw RecoveryGateError.mismatch }
            switch settlement {
            case .acknowledged(let now):
                let next = claim.previousDelete == nil ? now.addingTimeInterval(Self.finalCleanupDelay) : nil
                guard try await sql.raw("""
                    UPDATE public.stored_artifacts SET cleanup_after = \(bind: next), last_deleted_at = coalesce(last_deleted_at, \(bind: now))
                    WHERE id = \(bind: claim.reference.id) AND state = 'discarding' RETURNING id
                    """)
                    .all().count == 1 else { throw RecoveryGateError.mismatch }
            case .notSubmitted:
                try await requeueDispatch(claim, on: sql)
            case .reconciled(let evidence):
                // Quiescence does not establish deletion success. Invalidate the old claim and retain deletion history for retry.
                try await requeueDispatch(claim, on: sql)
                let bindingDigest = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(dispatch)).base64EncodedString()
                let version = [bindingDigest, evidence.evidenceDigest.base64EncodedString(), evidence.approvalID.uuidString.lowercased()]
                    .joined(separator: ":")
                try await AuditRepository.recordMutation(.init(
                    context: .init(actor: evidence.operatorActor, correlationID: dispatch.id),
                    action: .artifactCleanupDispatchReconciled,
                    scope: .platform,
                    target: .init(id: claim.reference.id, version: version)
                ), on: transaction)
            }
        }
    }

    private static func requeueDispatch(_ claim: JournaledCleanupClaim, on sql: any SQLDatabase) async throws {
        // Move eligibility strictly beyond the previous lease so a queued copy of that claim cannot dispatch again.
        guard try await sql.raw("""
            UPDATE public.stored_artifacts SET cleanup_after = greatest(cleanup_after + INTERVAL '1 microsecond', clock_timestamp())
                WHERE id = \(bind: claim.reference.id) AND state = 'discarding' RETURNING id
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
    }

    private static func validateClaim(
        _ claim: JournaledCleanupClaim, runtime: RecoveryMembershipRuntime, on transaction: any Database
    ) async throws -> any SQLDatabase {
        guard claim.writer == runtime.gates.writer, try claim.request.matches(claim.reference), let sql = transaction as? any SQLDatabase,
              let row = try await claim.request.lockedArtifact(on: transaction) else { throw RecoveryGateError.mismatch }
        let receipt = try await claim.request.requireSealed(row, runtime: runtime, on: sql)
        guard receipt.operation.request == .artifactDiscard(claim.request), receipt.operation.scopes.journal == claim.request.scopes,
              receipt.outbox == claim.result, try await sql.raw("""
                SELECT 1 FROM public.stored_artifacts WHERE id = \(bind: claim.reference.id) AND state = 'discarding'
                    AND (extract(epoch FROM cleanup_after) * 1000000)::bigint = \(bind: claim.lease)
                    AND (extract(epoch FROM last_deleted_at) * 1000000)::bigint IS NOT DISTINCT FROM \(bind: claim.previousDelete)
                """)
                    .all().count == 1 else { throw RecoveryGateError.mismatch }
        return sql
    }
}
