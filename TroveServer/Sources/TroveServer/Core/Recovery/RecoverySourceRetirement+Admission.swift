// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension RecoverySourceRetirement {
    /// Actual native consumers hold the same participant lock as registration and restriction preparation.
    /// Under that lock, take a fresh pending read; do not wait for a gate scope while holding an owner row.
    static func requireAvailable(
        participant: UUID,
        on database: any Database,
        source: UUID? = nil,
        registration: UUID? = nil,
        requireRecovery: Bool = false
    ) async throws {
        let sql = try sql(database)
        if try await RecoveryWithdrawal.inactive(on: sql) {
            guard !requireRecovery else { throw RecoveryGateError.inactive }
            return
        }
        if database.inTransaction {
            try await TeamRows.requireReadCommittedRecheck(on: database)
            guard try await sql.raw("SELECT singleton FROM public.recovery_environment WHERE active FOR SHARE NOWAIT").all().count == 1 else {
                throw RecoveryGateError.inactive
            }
        } else {
            guard try await sql.raw("SELECT singleton FROM public.recovery_environment WHERE active").all().count == 1 else {
                throw RecoveryGateError.inactive
            }
        }
        guard try await sql.raw("""
            SELECT 1 FROM public.recovery_pending p WHERE p.writing AND (
                (p.scope_kind = 3 AND p.scope_id = \(bind: participant))
                OR (p.scope_kind = 4 AND p.scope_id = \(bind: source))
                OR (p.scope_kind = 5 AND p.scope_namespace = \(bind: participant) AND p.scope_id = \(bind: registration))
            ) LIMIT 1
            """)
            .all().isEmpty else { throw RecoveryGateError.pending }
    }

    static func hasSourceMarker(_ id: UUID, on sql: any SQLDatabase) async throws -> Bool {
        try await !sql.raw("""
            SELECT id FROM audit_events WHERE action = 'source.revoked' AND source_binding_id = \(bind: id) LIMIT 1
            """)
            .all().isEmpty
    }

    static func hasInstallationMarker(_ registration: UUID, participant: UUID, on sql: any SQLDatabase) async throws -> Bool {
        try await !sql.raw("""
            SELECT id FROM audit_events WHERE action = 'source.installation.revoked'
                AND participant_id = \(bind: participant) AND target_id = \(bind: registration) LIMIT 1
            """)
            .all().isEmpty
    }

    static func requireActive(_ source: SourceBinding, on database: any Database, registration: UUID? = nil) async throws {
        try await requireAvailable(participant: source.participantID, on: database, source: source.id, registration: registration)
        let sql = try sql(database)
        guard source.revokedAt == nil, try await !hasSourceMarker(source.id, on: sql) else {
            throw ServerError.conflict("Source binding is not active")
        }
        if let registration, try await hasInstallationMarker(registration, participant: source.participantID, on: sql) {
            throw ServerError.conflict("Source installation is not active")
        }
    }

    /// Missing-row markers may refer to a participant incarnation omitted by the checkpoint. Resolve its immutable
    /// principal only when there is potentially intersecting retirement evidence. Never treat a new row as proof of authority.
    static func requireUnretiredRegistration(
        _ registration: UUID, participant: UUID, actor: AuditActor, recovery: RecoveryMembershipMode, on transaction: any Database
    ) async throws {
        let sql = try sql(transaction)
        guard try await !hasInstallationMarker(registration, participant: participant, on: sql) else {
            throw ServerError.conflict("Source installation is not active")
        }
        let rows = try await sql.raw("""
            SELECT id FROM audit_events WHERE action = 'source.installation.revoked' AND target_id = \(bind: registration) LIMIT 1
            """)
            .all()
        if !rows.isEmpty, try await !RecoveryWithdrawal.inactive(on: sql) {
            guard case .active(let runtime) = recovery else { throw RecoveryGateError.inactive }
            let principal = try await runtime.principal(actor, transaction)
            let prefix = "source-retirement.v1:\(principal.uuidString.lowercased()):%"
            guard try await sql.raw("""
                SELECT id FROM audit_events WHERE action = 'source.installation.revoked'
                    AND target_id = \(bind: registration) AND target_version LIKE \(bind: prefix) LIMIT 1
                """)
                .all().isEmpty else { throw ServerError.conflict("Source installation is not active") }
        }
    }

    static func requireUnretiredLogicalSource(
        _ kind: SourceRepositoryKind, participant: UUID, actor: AuditActor, recovery: RecoveryMembershipMode, on transaction: any Database
    ) async throws {
        let sql = try sql(transaction)
        let pattern = "source-retirement.v1:%:\(kind.rawValue):%"
        guard try await sql.raw("""
            SELECT id FROM audit_events WHERE action = 'source.revoked' AND participant_id = \(bind: participant)
                AND target_version LIKE \(bind: pattern) LIMIT 1
            """)
            .all().isEmpty else { throw ServerError.conflict("Logical source is not active") }
        let rows = try await sql.raw("""
            SELECT id FROM audit_events WHERE action = 'source.revoked' AND target_version LIKE \(bind: pattern) LIMIT 1
            """)
            .all()
        if !rows.isEmpty, try await !RecoveryWithdrawal.inactive(on: sql) {
            guard case .active(let runtime) = recovery else { throw RecoveryGateError.inactive }
            let principal = try await runtime.principal(actor, transaction)
            let prefix = "source-retirement.v1:\(principal.uuidString.lowercased()):\(kind.rawValue):%"
            guard try await sql.raw("""
                SELECT id FROM audit_events WHERE action = 'source.revoked' AND target_version LIKE \(bind: prefix) LIMIT 1
                """)
                .all().isEmpty else { throw ServerError.conflict("Logical source is not active") }
        }
    }
}
