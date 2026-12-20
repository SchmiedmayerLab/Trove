// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import SQLKit


extension RecoveryMembershipReplay {
    // Ordinary repositories use the current clock. Replay must retain the original cutoff to the microsecond.
    func timestamp(_ micros: Int64) -> SQLQueryString {
        """
        (TIMESTAMPTZ 'epoch' + \(bind: micros / 1_000_000)::bigint * INTERVAL '1 second'
            + \(bind: micros % 1_000_000)::bigint * INTERVAL '1 microsecond')
        """
    }

    func audit(_ event: AuditEvent, apply: Bool, on sql: any SQLDatabase) async throws {
        if apply {
            guard let transaction = sql as? any Database else { throw RecoveryGateError.unsupportedDatabase }
            try await AuditRepository.recordMutation(event, on: transaction)
        }
        let scope: SQLQueryString
        switch event.scope {
        case .group(let team):
            scope = "group_id = \(bind: team) AND study_id IS NULL"
        case let .study(study, team):
            scope = "group_id = \(bind: team) AND study_id = \(bind: study)"
        default:
            throw RecoveryGateError.invalid
        }
        guard try await sql.raw("""
            SELECT id FROM public.audit_events WHERE correlation_id = \(bind: event.context.correlationID)
                AND actor_issuer = \(bind: event.context.actor.issuer) AND actor_subject = \(bind: event.context.actor.subject)
                AND action = \(bind: event.action.rawValue) AND target_id = \(bind: event.target.id) AND outcome = 'succeeded'
                AND \(scope) AND target_version IS NOT DISTINCT FROM \(bind: event.target.version)
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
    }
}
