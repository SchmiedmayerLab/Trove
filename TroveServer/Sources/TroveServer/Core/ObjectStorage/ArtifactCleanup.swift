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


struct ArtifactCleanupReport: Sendable {
    var deleted = 0
    var failed = 0
}


extension ArtifactStore {
    /// The delay after an artifact's first successful deletion until the one final deletion. An interrupted remote PUT
    /// can complete after a DELETE has returned; uploads hold a lease of at most an hour, so this delay outlasts them.
    static let finalCleanupDelay: TimeInterval = 86_400

    /// Operator-only bounded sweep. An artifact is deleted once, and once more after ``finalCleanupDelay``; then it
    /// leaves the cleanup queue. A failed deletion stays claimed and becomes eligible again after an hour. Only the
    /// claim that moves an artifact into `discarding` records the discard audit event, so each artifact has one, also
    /// across retries and for a recording whose failed upload already scheduled its discard.
    func cleanup(
        limit: Int = 100, now: Date = Date(), auditContext: AuditEvent.Context = .artifactCleanup()
    ) async throws -> ArtifactCleanupReport {
        guard (1...100).contains(limit) else { throw Failure.invalidCleanupBatch }
        guard !database.inTransaction else { throw Failure.operationInsideTransaction }
        let claims = try await claimCleanup(limit: limit, now: now, auditContext: auditContext)
        var report = ArtifactCleanupReport()
        for (reference, deletedBefore) in claims {
            try Task.checkCancellation()
            do {
                try await storage.delete(key: reference.key)
                try await deleteDerivedArtifacts(of: reference)
                // The first deletion schedules the final one; the final deletion removes the artifact from the queue.
                let update = StoredArtifact.query(on: database)
                    .filter(\.$id == reference.id)
                    .filter(\.$state == .discarding)
                if deletedBefore {
                    try await update.set(\.$cleanupAfter, to: nil).update()
                } else {
                    try await update
                        .set(\.$lastDeletedAt, to: now)
                        .set(\.$cleanupAfter, to: now.addingTimeInterval(Self.finalCleanupDelay))
                        .update()
                }
                report.deleted += 1
            } catch {
                try Task.checkCancellation()
                // The durable claim stays retryable; never discard its recovery locator.
                report.failed += 1
            }
        }
        return report
    }

    /// Entries derived from the deleted bytes go with them, unless another kept artifact holds the same bytes.
    private func deleteDerivedArtifacts(of reference: ArtifactReference) async throws {
        guard let sql = database as? any SQLDatabase else { throw Failure.unsupportedDatabase }
        let kept = try await sql.raw("""
            SELECT id FROM stored_artifacts
            WHERE digest = \(bind: reference.digest) AND id <> \(bind: reference.id) AND state <> 'discarding'
            LIMIT 1
            """)
            .all()
        guard kept.isEmpty else {
            return
        }
        try await DerivedArtifactCache(storage: storage).deleteSource(reference.digest)
    }

    /// Returns each claimed artifact and whether an earlier sweep already deleted it.
    private func claimCleanup(
        limit: Int, now: Date, auditContext: AuditEvent.Context
    ) async throws -> [(reference: ArtifactReference, deletedBefore: Bool)] {
        try await database.transaction { transaction in
            let records = try await StoredArtifact.query(on: transaction)
                .filter(\.$cleanupAfter <= now)
                .filter(\.$state != .retained)
                // Exclude protected rows before limiting the batch. A damaged registry state
                // must not let referenced artifacts repeatedly starve later cleanup candidates.
                .filter(.custom(SQLRaw("""
                    NOT EXISTS (SELECT 1 FROM enrollment_consents WHERE artifact_id = stored_artifacts.id)
                    AND NOT EXISTS (SELECT 1 FROM published_studies WHERE artifact_id = stored_artifacts.id)
                    AND NOT EXISTS (SELECT 1 FROM clinical_recording_attachments WHERE artifact_id = stored_artifacts.id)
                    AND NOT EXISTS (SELECT 1 FROM task_completions WHERE response_artifact_id = stored_artifacts.id)
                    """)))
                .sort(\.$cleanupAfter)
                .sort(\.$id)
                .limit(limit)
                .all()
            var claimed: [(reference: ArtifactReference, deletedBefore: Bool)] = []
            for record in records where try await self.fenceCleanup(record, now: now, on: transaction) {
                let reference = try record.reference()
                let deletedBefore = record.lastDeletedAt != nil
                if record.state != .discarding {
                    let event = AuditEvent(
                        context: auditContext,
                        action: reference.scope.discardAction,
                        scope: reference.scope.auditScope,
                        target: .init(id: try record.requireID())
                    )
                    try await AuditRepository.recordMutation(event, on: transaction)
                }
                claimed.append((reference, deletedBefore))
            }
            return claimed
        }
    }

    private func fenceCleanup(_ record: StoredArtifact, now: Date, on transaction: any Database) async throws -> Bool {
        guard let sql = transaction as? any SQLDatabase else { throw Failure.unsupportedDatabase }
        let result = try await sql.raw("""
            UPDATE stored_artifacts SET state = 'discarding', cleanup_after = \(bind: now.addingTimeInterval(3600))
            WHERE id = \(bind: record.requireID()) AND state <> 'retained' AND cleanup_after <= \(bind: now)
              AND (last_deleted_at IS NULL) = \(bind: record.lastDeletedAt == nil) AND state = \(bind: record.state.rawValue)
              AND NOT EXISTS (SELECT 1 FROM enrollment_consents WHERE artifact_id = stored_artifacts.id)
              AND NOT EXISTS (SELECT 1 FROM published_studies WHERE artifact_id = stored_artifacts.id)
              AND NOT EXISTS (SELECT 1 FROM clinical_recording_attachments WHERE artifact_id = stored_artifacts.id)
              AND NOT EXISTS (SELECT 1 FROM task_completions WHERE response_artifact_id = stored_artifacts.id)
            RETURNING id
            """)
            .first()
        return result != nil
    }
}
