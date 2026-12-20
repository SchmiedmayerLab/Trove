// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


struct RecoveryGateDispatchCleanupError: Error, CustomStringConvertible {
    let operationError: any Error
    let cleanupError: any Error

    var description: String { "Could not reconcile the recovery dispatch after an operation failed." }
}


extension RecoveryGateRepository: RecoveryReservationAuthority {
    private static func winnerDigest(
        _ decision: RecoveryJournal.ReservationDecision, proposed: RecoveryJournalReservation
    ) throws -> Data {
        let winner: RecoveryJournalReservation
        switch decision {
        case .confirmed:
            winner = proposed
        case .occupied(let occupied):
            try occupied.validate()
            guard occupied.binding.environmentID == proposed.binding.environmentID,
                  occupied.binding.datasetGeneration == proposed.binding.datasetGeneration,
                  occupied.binding.writerEpoch <= proposed.binding.writerEpoch,
                  occupied.sequence == proposed.sequence, occupied.operationID != proposed.operationID else {
                throw RecoveryGateError.mismatch
            }
            winner = occupied
        }
        return try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(winner))
    }

    /// Commit the dispatch token before calling the journal. No SQL connection or row lock spans external I/O.
    /// A returned or thrown callback can quiesce its exact token. A process that disappears leaves its token
    /// unresolved until independently fenced and reconciled. Another attempt cannot steal an active token.
    func withExclusiveCandidate(
        _ reservation: RecoveryJournalReservation,
        attempt: @Sendable () async throws -> RecoveryJournal.ReservationDecision
    ) async throws -> RecoveryJournal.ReservationDecision {
        guard !database.inTransaction else { throw RecoveryGateError.invalid }
        guard let attemptPool else { throw RecoveryGateError.unsupportedDatabase }
        let operation = try boundOperation(reservation)
        let dispatch = UUID()
        var started = false
        do {
            try await updateCandidate(reservation, operation: operation, dispatch: dispatch, action: "start", pool: attemptPool)
            started = true
            let readback = try await attempt()
            let winner = try Self.winnerDigest(readback, proposed: reservation)
            try await completeCandidate(
                reservation, operation: operation, dispatch: dispatch, action: "finish", pool: attemptPool, observed: winner
            )
            return readback
        } catch RecoveryGateError.pending where !started {
            // Admission did not acquire the token. Leave the contending transaction alone.
            throw RecoveryGateError.pending
        } catch RecoveryGateError.mismatch where !started {
            // A definitive mismatch cannot have acquired the dispatch token.
            throw RecoveryGateError.mismatch
        } catch {
            // The callback has exited. A retry may reconcile only these same canonical bytes. If this
            // completion fails permanently, the active token still prevents replacement or another dispatch.
            let operationError = error
            do {
                try await completeCandidate(reservation, operation: operation, dispatch: dispatch, action: "quiesce", pool: attemptPool)
            } catch {
                throw RecoveryGateDispatchCleanupError(operationError: operationError, cleanupError: error)
            }
            throw operationError
        }
    }

    private func completeCandidate(
        _ reservation: RecoveryJournalReservation,
        operation: RecoveryGateOperation,
        dispatch: UUID,
        action: String,
        pool: RecoveryGateAttemptPool,
        observed: Data? = nil
    ) async throws {
        // Completion still owns its token if the caller is cancelled. Each NOWAIT attempt ends
        // its transaction before the delay, leaving the pool free for unrelated scopes.
        try await Task {
            while true {
                do {
                    try await updateCandidate(
                        reservation, operation: operation, dispatch: dispatch, action: action, pool: pool, observed: observed
                    )
                    return
                } catch RecoveryGateError.pending {
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
        }.value
    }

    private func updateCandidate(
        _ reservation: RecoveryJournalReservation,
        operation: RecoveryGateOperation,
        dispatch: UUID,
        action: String,
        pool: RecoveryGateAttemptPool,
        observed: Data? = nil
    ) async throws {
        guard let sequence = Int64(exactly: reservation.sequence), sequence > 0 else { throw RecoveryGateError.invalid }
        let digest = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(reservation))
        try await Self.transaction(on: pool.database) { _, sql in
            let row = try await sql.raw("""
                SELECT public.trove_recovery_candidate(
                    \(bind: action), \(bind: writer.environmentID), \(bind: writer.datasetGeneration), \(bind: databaseEpoch),
                    \(bind: operation.scopes.json)::text::jsonb, \(bind: operation.id), \(bind: operation.requestBytes),
                    \(bind: sequence), \(bind: digest), \(bind: dispatch), \(bind: observed)
                ) AS status
                """)
                .first()
            guard let row else { throw RecoveryGateError.invalid }
            switch try row.decode(column: "status", as: String.self) {
            case "ok": return
            case "pending": throw RecoveryGateError.pending
            default: throw RecoveryGateError.mismatch
            }
        }
    }
}
