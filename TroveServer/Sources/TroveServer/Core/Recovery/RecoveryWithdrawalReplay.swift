// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension RecoveryMembershipReplay {
    /// An older checkpoint may contain only a prefix of the accepted revisions. Keep exactly that
    /// evidence and its grants. Advance directly to the terminal version without adopting anything.
    func withdraw(
        _ request: RecoveryWithdrawal, _ effect: RecoveryWithdrawalEffect, apply: Bool, on transaction: any Database
    ) async throws {
        guard let sql = transaction as? any SQLDatabase else { throw RecoveryGateError.unsupportedDatabase }
        let id = request.enrollmentID
        let (enrollment, identity) = try await RecoveryWithdrawal.lock(
            participantID: request.participantID, enrollmentID: id, actor: nil, on: transaction
        )
        let time = Date(timeIntervalSince1970: Double(effect.effectiveAtMicroseconds) / 1_000_000)
        let actual = try await RecoveryWithdrawal.capture(
            enrollment, principalID: principal(identity, transaction), at: time, on: transaction
        )
        try request.verifyOwner(actual)
        let next = request.adoptions.dropFirst(actual.adoptions.count).first
        guard request.adoptions.starts(with: actual.adoptions),
              next.map({ actual.revision <= $0.revision }) ?? (actual.revision == request.revision),
              apply ? enrollment.withdrawnAt == nil && actual.validHistory : enrollment.stateVersion == effect.resultingVersion else {
            throw RecoveryGateError.mismatch
        }
        let event = AuditEvent(
            context: .init(actor: .init(issuer: "urn:trove:recovery", subject: "withdrawal-replay"), correlationID: effect.auditID),
            action: .enrollmentWithdrawn,
            scope: .study(studyID: request.studyID, groupID: request.teamID),
            target: .init(id: id, version: String(effect.resultingVersion))
        )
        if apply {
            let instant = timestamp(effect.effectiveAtMicroseconds)
            guard try await sql.raw("""
                UPDATE public.enrollments SET withdrawn_at = \(instant), state_version = \(bind: effect.resultingVersion)
                WHERE id = \(bind: id) AND state_version = \(bind: actual.predecessorVersion) AND withdrawn_at IS NULL
                    AND participant_id = \(bind: request.participantID) AND study_id = \(bind: request.studyID)
                RETURNING id
                """)
                .all().count == 1 else { throw RecoveryGateError.mismatch }
            enrollment.withdrawnAt = time
            enrollment.stateVersion = effect.resultingVersion
        }
        try await audit(event, apply: apply, on: sql)
        let tasks = try TaskOccurrenceStore(
            on: transaction, enrollment: enrollment, context: event.context, scope: event.scope, horizonDays: 0
        )
        let watermark = try await tasks.watermark()
        guard watermark >= 0, watermark <= effect.taskClosureBase,
              enrollment.taskClosureBase.map({ $0 == watermark }) ?? true else { throw RecoveryGateError.mismatch }
        if apply {
            _ = try await tasks.reconcile(now: time)
        }
        guard try await sql.raw("""
            SELECT id FROM public.enrollments WHERE id = \(bind: id) AND state_version = \(bind: effect.resultingVersion)
                AND withdrawn_at = \(timestamp(effect.effectiveAtMicroseconds)) AND task_closure_base = \(bind: watermark)
                AND NOT EXISTS (SELECT FROM public.task_occurrences WHERE enrollment_id = \(bind: id) AND invalidated_at IS NULL)
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
    }
}
