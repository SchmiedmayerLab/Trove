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


extension ProviderIngestionService {
    /// Advances the checkpoint once the whole page is accepted. Completing a pass also moves the start of the next one.
    func complete(_ dispatch: Dispatch, now: Date) async throws {
        try await database.transaction { transaction in
            let authorized = try await dispatch.authority.lock(on: transaction)
            let sql = try ProviderSQL.sql(transaction)
            let checkpointID = dispatch.authority.checkpointID
            let row = try await stagedPage(dispatch, on: sql)
            let isComplete = try row.decode(column: "page_complete", as: Bool.self)
            guard dispatch.pageSequence < Int64.max else { throw ProviderFailure.capacityExceeded }
            let next = isComplete ? now.addingTimeInterval(try await interval(dispatch, current: authorized.current, on: sql)) : now
            // A failure ends with the pass. Its first page alone does not show that the failing page succeeds.
            let failure: SQLQueryString = isComplete ? "failure_count = 0, failure_kind = NULL," : ""
            try await sql.raw("""
                UPDATE provider_checkpoints SET cursor = \(bind: row.decode(column: "next_cursor", as: String?.self)), next_cursor = NULL,
                    lease_id = NULL, lease_until = NULL, acquired_at = NULL, acquisition_facts = NULL, \(failure)
                    page_sequence = page_sequence + 1, next_attempt = \(bind: next),
                    status = \(bind: isComplete && dispatch.request.isHistory ? "complete" : "ready") WHERE id = \(bind: checkpointID)
                """)
                .run()
            if case .changes(let since) = dispatch.request.query, isComplete {
                let covered = try row.decode(column: "resume_from", as: Int64.self)
                try await sql.raw("""
                    UPDATE provider_checkpoints SET resume_from = NULL,
                        accepted_through = \(bind: Date(timeIntervalSince1970: TimeInterval(covered))),
                        changed_since = \(bind: max(since, covered - ProviderCheckpoint.changeOverlap)) WHERE id = \(bind: checkpointID)
                    """)
                    .run()
            }
            try await sql.raw("""
                UPDATE provider_connections SET last_successful_fetch = \(bind: Date()), data_refused_since = NULL WHERE id = \(bind: dispatch.authority.connectionID)
                """)
                .run()
            try await AuditRepository.recordMutation(.init(
                context: authorized.audit,
                action: .providerPageAccepted,
                scope: .participantProvider(participantID: dispatch.authority.participantID, registrationID: dispatch.authority.registrationID),
                target: .init(id: checkpointID, version: String(dispatch.pageSequence))
            ), on: transaction)
        }
    }

    /// A consent that was recorded during the pass does not wait: its windows are not carried yet.
    private func interval(
        _ dispatch: Dispatch, current: [ProviderDemand], on sql: any SQLDatabase
    ) async throws -> TimeInterval {
        let demands = current.filter { client.qualifiedSourceTokens.contains($0.sourceToken) }
        let store = ProviderCheckpointStore(connectionID: dispatch.authority.connectionID, sql: sql)
        guard !dispatch.request.isHistory, try await store.checkpoint(dispatch.authority.checkpointID).coverage.carries(demands) else {
            return 0
        }
        return ProviderCheckpoint.changeInterval
    }

    /// Waits until this server's clock reaches a recorded time. This is no failure and counts as none.
    func postpone(_ checkpointID: UUID, dispatch: Dispatch?, seconds: Int, now: Date) async throws {
        let sql = try ProviderSQL.sql(database)
        let holder = leaseHolder(of: dispatch, now: now)
        try await sql.raw("""
            UPDATE provider_checkpoints SET next_attempt = \(bind: max(now, Date()).addingTimeInterval(TimeInterval(seconds))),
                lease_id = NULL, lease_until = NULL
            WHERE id = \(bind: checkpointID) AND \(holder)
            """)
            .run()
    }

    /// Keeps the failure with its own checkpoint, so that another one's success cannot hide it.
    func fail(_ checkpointID: UUID, dispatch: Dispatch?, failure: ProviderAttemptFailure, now: Date) async throws {
        let sql = try ProviderSQL.sql(database)
        let holder = leaseHolder(of: dispatch, now: now)
        guard let row = try await sql.raw("""
            UPDATE provider_checkpoints SET failure_count = failure_count + 1, failure_kind = \(bind: failure.kind.rawValue)
            WHERE id = \(bind: checkpointID) AND \(holder) RETURNING failure_count
            """)
            .first() else { return }
        let next = failure.nextAttempt(failures: try row.decode(column: "failure_count", as: Int.self), now: now)
        try await sql.raw("""
            UPDATE provider_checkpoints SET next_attempt = \(bind: next), lease_id = NULL, lease_until = NULL
            WHERE id = \(bind: checkpointID) AND \(holder)
            """)
            .run()
    }

    /// The dispatch's lease, or no live lease when nothing was dispatched.
    private func leaseHolder(of dispatch: Dispatch?, now: Date) -> SQLQueryString {
        (dispatch?.authority.leaseID).map { "lease_id = \(bind: $0)" } ?? "(lease_until IS NULL OR lease_until <= \(bind: now))"
    }

    /// The staged checkpoint row, once every record of the dispatched page has been accepted.
    private func stagedPage(_ dispatch: Dispatch, on sql: any SQLDatabase) async throws -> any SQLRow {
        let row = try await sql.raw("""
            SELECT page_complete, next_cursor, resume_from FROM provider_checkpoints
            WHERE id = \(bind: dispatch.authority.checkpointID) AND status = 'staged'
            """)
            .first()
        let unaccepted = try await sql.raw("""
            SELECT id FROM provider_staged_records WHERE checkpoint_id = \(bind: dispatch.authority.checkpointID)
                AND page_sequence = \(bind: dispatch.pageSequence) AND event_id IS NULL LIMIT 1
            """)
            .all()
        guard let row, unaccepted.isEmpty else {
            throw ProviderFailure.fenced
        }
        return row
    }
}
