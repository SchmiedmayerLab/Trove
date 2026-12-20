// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


extension StudyExportBrowserDownloads {
    struct Admission: Sendable {
        let recovery: RecoveryMembershipMode
        let session: Session
        let target: Target

        private func dependencies(on sql: any SQLDatabase) async throws -> RecoveryGateScopes {
            guard let team = try await sql.raw("SELECT group_id FROM public.studies WHERE id = \(bind: target.study)")
                .first(decodingColumn: "group_id", as: UUID.self) else { throw RecoveryGateError.missingTarget }
            let header = try await StudyExportCaptureStore(sql: sql).receipt(studyID: target.study, id: target.export).header
            let explicit = try ExportScope(header.scope).verifiedSubjectOwners(header.subjectOwners)
            var owners = explicit ?? [:]
            let members = try await sql.raw("""
                SELECT DISTINCT enrollment_id, participant_id FROM public.study_export_capture_members WHERE job_id = \(bind: target.export)
                """)
                .all()
            for row in members {
                let enrollment = try row.decode(column: "enrollment_id", as: UUID.self)
                let participant = try row.decode(column: "participant_id", as: UUID.self)
                guard explicit == nil || explicit?[enrollment] == participant,
                      owners[enrollment] == nil || owners[enrollment] == participant else { throw RecoveryGateError.mismatch }
                owners[enrollment] = participant
            }
            var keys: Set<RecoveryScopeID> = [.browserSession(session.binding), .study(team: team, study: target.study)]
            for (enrollment, participant) in owners {
                keys.insert(.enrollment(team: team, study: target.study, participant: participant, enrollment: enrollment))
            }
            return try RecoveryGateScopes(read: keys)
        }

        func begin(on sql: any SQLDatabase) async throws -> RecoveryGateScopes? {
            guard case .active(let runtime) = recovery else {
                guard try await RecoveryWithdrawal.inactive(on: sql) else { throw RecoveryGateError.inactive }
                return nil
            }
            let scopes = try await dependencies(on: sql)
            try await runtime.gates.browserEffect(scopes, finalizing: false, on: sql)
            guard try await !session.binding.hasDecision(on: sql) else { throw ServerError.forbidden }
            return scopes
        }

        func finish(_ scopes: RecoveryGateScopes?, on sql: any SQLDatabase) async throws {
            guard case .active(let runtime) = recovery else {
                guard scopes == nil, try await RecoveryWithdrawal.inactive(on: sql) else { throw RecoveryGateError.inactive }
                return
            }
            guard let scopes, try await dependencies(on: sql) == scopes else { throw RecoveryGateError.mismatch }
            try await runtime.gates.browserEffect(scopes, finalizing: true, on: sql)
            guard try await !session.binding.hasDecision(on: sql) else { throw ServerError.forbidden }
            let ids = scopes.read.compactMap { key -> UUID? in
                if case .enrollment(_, _, _, let enrollment) = key {
                    return enrollment
                }
                return nil
            }
            try await RecoveryWithdrawal.requireAvailable(ids, on: sql)
        }
    }

    var writer: RecoveryJournalBinding? {
        guard case .active(let runtime) = configuration.recovery else {
            return nil
        }
        return runtime.gates.writer
    }

    func admission(_ session: Session, target: Target) -> Admission {
        Admission(recovery: configuration.recovery, session: session, target: target)
    }

    func protect(_ transfer: Redemption, scopes: RecoveryGateScopes?, on sql: any SQLDatabase) async throws {
        guard case .active(let runtime) = configuration.recovery else {
            return
        }
        guard let scopes, let transaction = sql as? any Database else { throw RecoveryGateError.invalid }
        let principal = try await runtime.principal(transfer.session.actor, transaction)
        let binding = runtime.gates.writer
        guard try await sql.raw("""
            INSERT INTO public.recovery_browser_transfers
                (id, environment_id, generation, epoch, session_key, principal_id, team_id, study_id, export_id,
                    attempt_id, descriptor_digest, scopes, authorized_state)
            SELECT t.id, \(bind: binding.environmentID), \(bind: binding.datasetGeneration), \(bind: try runtime.gates.databaseEpoch),
                t.session_key, \(bind: principal), s.group_id, t.study_id, t.export_id, \(bind: transfer.descriptor.scope.attemptID),
                sha256(t.descriptor), \(bind: try scopes.json)::text::jsonb, t.state
            FROM public.browser_export_transfers t JOIN public.studies s ON s.id = t.study_id
            WHERE t.id = \(bind: transfer.id) RETURNING id
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
    }

    /// Only the private writer can attest this transition. A serving-role audit alone grants no authority.
    func authorize(
        _ transfer: Redemption, scopes: RecoveryGateScopes?, state: State, on sql: any SQLDatabase, correlation: UUID? = nil
    ) async throws {
        guard transfer.writer == writer else { throw RecoveryGateError.mismatch }
        guard case .active(let runtime) = configuration.recovery else {
            return
        }
        guard let scopes, let transaction = sql as? any Database else { throw RecoveryGateError.invalid }
        let principal = try await runtime.principal(transfer.session.actor, transaction)
        let binding = runtime.gates.writer
        guard try await sql.raw("""
            UPDATE public.recovery_browser_transfers b SET authorized_state = \(bind: state.rawValue),
                release_correlation = coalesce(\(bind: correlation)::uuid, b.release_correlation)
            FROM public.browser_export_transfers t
            WHERE b.id = \(bind: transfer.id) AND b.id = t.id AND b.session_key = t.session_key AND NOT b.retired
                AND b.environment_id = \(bind: binding.environmentID) AND b.generation = \(bind: binding.datasetGeneration)
                AND b.epoch = \(bind: try runtime.gates.databaseEpoch) AND b.principal_id = \(bind: principal)
                AND b.study_id = t.study_id AND b.export_id = t.export_id AND b.attempt_id = \(bind: transfer.descriptor.scope.attemptID)
                AND b.descriptor_digest = sha256(t.descriptor) AND b.scopes = \(bind: try scopes.json)::text::jsonb
                AND b.confirmed_bytes = t.bytes_sent AND b.authorized_state = t.state
                AND (b.delivery_id IS NULL OR b.authorized_state = \(bind: state.rawValue))
            RETURNING b.id
            """)
            .all().count == 1 else { throw RecoveryGateError.mismatch }
    }

    func load(
        _ target: Target, id: UUID, session: Session, scopes: RecoveryGateScopes?, on sql: any SQLDatabase
    ) async throws -> (Redemption, Progress) {
        let lock: SQLQueryString = sql.dialect.name == "postgresql" ? "FOR UPDATE" : ""
        guard let row = try await sql.raw("""
            SELECT issuer, subject, client_id, session_id, token_expires_at, descriptor, state, bytes_sent
            FROM browser_export_transfers WHERE id = \(bind: id) AND session_key = \(bind: RedactedSQLBind(value: session.key))
                AND study_id = \(bind: target.study) AND export_id = \(bind: target.export) AND expires_at > \(Self.now(on: sql)) \(lock)
            """)
            .first(), try Session(row: row).binding == session.binding else { throw ServerError.forbidden }
        let archive = try descriptor(row)
        guard archive.scope.jobID == target.export else { throw ServerError.forbidden }
        let transfer = try Redemption(
            id: id,
            session: session,
            target: target,
            writer: writer,
            scopes: scopes,
            tokenExpiry: Date(timeIntervalSince1970: row.decode(column: "token_expires_at", as: Double.self)),
            descriptor: archive
        )
        return try (transfer, Progress(state: state(row), bytesSent: row.decode(column: "bytes_sent", as: Int64.self)))
    }

    /// Discover the scope without consuming the grant. Repeat the lookup under the ordered locks.
    private func capabilityTransfer(_ capability: String, target: Target, redeeming: Bool) async throws -> Redemption {
        guard Archive.isHexDigest(capability) else { throw ServerError.forbidden }
        let hash = Self.digest(capability)
        let lookup: SQLQueryString = """
            SELECT id, issuer, subject, client_id, session_id FROM browser_export_transfers
            WHERE capability_hash = \(bind: RedactedSQLBind(value: hash)) AND study_id = \(bind: target.study)
                AND export_id = \(bind: target.export)
            """
        guard let row = try await sql.raw(lookup).first() else { throw ServerError.forbidden }
        let session = try Session(row: row)
        let id = try row.decode(column: "id", as: UUID.self)
        if redeeming, writer != nil { try await verifySession(session) }
        return try await database.transaction { database in
            let sql = try await Self.transactionSQL(database)
            let gate = admission(session, target: target)
            let scopes = try await gate.begin(on: sql)
            guard try await Self.lockOpen(session, on: sql) else { throw ServerError.forbidden }
            let (transfer, progress) = try await load(target, id: id, session: session, scopes: scopes, on: sql)
            guard let current = try await sql.raw(lookup).first(), try current.decode(column: "id", as: UUID.self) == id else {
                throw ServerError.forbidden
            }
            if redeeming {
                guard progress.state == .awaiting else { throw ServerError.forbidden }
                try await authorize(transfer, scopes: scopes, state: .streaming, on: sql)
                let now = Self.now(on: sql)
                guard try await sql.raw("""
                    UPDATE browser_export_transfers SET state = 'streaming', expires_at = \(now) + \(bind: configuration.idleSeconds)
                    WHERE id = \(bind: id) AND state = 'awaiting' AND expires_at > \(now) AND token_expires_at > \(now) RETURNING id
                    """)
                    .all().count == 1 else { throw ServerError.forbidden }
            } else if progress.state.cancellable {
                try await authorize(transfer, scopes: scopes, state: .cancelled, on: sql)
                try await sql.raw("UPDATE browser_export_transfers SET state = 'cancelled' WHERE id = \(bind: id)").run()
            }
            try await gate.finish(scopes, on: sql)
            return transfer
        }
    }

    func redeem(target: Target, capability: String) async throws -> Redemption {
        try await capabilityTransfer(capability, target: target, redeeming: true)
    }

    func cancel(target: Target, capability: String) async throws {
        _ = try await capabilityTransfer(capability, target: target, redeeming: false)
    }
}
