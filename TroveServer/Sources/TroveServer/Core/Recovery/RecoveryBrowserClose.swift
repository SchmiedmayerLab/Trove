// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit


/// Both UUID columns together preserve all 256 bits of the native length-prefixed session digest.
struct RecoveryBrowserSession: Codable, Hashable, Sendable {
    let id: UUID
    let namespace: UUID

    var key: String {
        (id.uuidString + namespace.uuidString).replacingOccurrences(of: "-", with: "").lowercased()
    }

    var scopes: RecoveryJournalScopes { .init(read: [], write: [.browserSession(self)]) }

    init(identity: String) {
        let digest = RecoveryJournalEncoding.digest(Data(identity.utf8))
        id = digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        namespace = digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(fromByteOffset: 16, as: uuid_t.self)) }
    }

    func requireOpen(on sql: any SQLDatabase) async throws {
        let closed = try await sql.raw("""
            SELECT closed FROM public.browser_export_session_fences WHERE session_key = \(bind: RedactedSQLBind(value: key)) FOR UPDATE
            """)
            .first(decodingColumn: "closed", as: Bool.self)
        guard closed != true else { throw RecoveryGateError.mismatch }
    }

    func decisionFilter() throws -> SQLQueryString {
        let keys = try RecoveryGateScopes(journal: scopes).json
        return """
            scopes -> 0 ? 'browser_session' AND scopes = \(bind: keys)::text::jsonb AND outbox IS NOT NULL
            AND (convert_from(outbox, 'UTF8')::jsonb -> 'outcome') ? 'browserClosed'
            """
    }

    func hasDecision(on sql: any SQLDatabase) async throws -> Bool {
        try await sql.raw("""
            SELECT 1 FROM public.recovery_operations WHERE \(try decisionFilter()) LIMIT 1
            """)
            .all().count == 1
    }
}


struct RecoveryBrowserCloseEffect: Codable, Equatable, Sendable {
    let auditID: UUID
    let effectiveAtMicroseconds: Int64

    func validate() throws {
        guard (1..<253_402_300_800_000_000).contains(effectiveAtMicroseconds) else { throw RecoveryJournalError.invalidRecord }
    }
}


struct RecoveryBrowserClose: Codable, Equatable, Sendable {
    typealias Downloads = StudyExportBrowserDownloads

    struct Transfer: Codable, Equatable, Sendable {
        let id: UUID
        let studyID: UUID
        let exportID: UUID
        let attemptID: UUID
        let mintEpoch: Int64
        let predecessor: Downloads.State

        func matches(_ other: Self) -> Bool {
            id == other.id && studyID == other.studyID && exportID == other.exportID && attemptID == other.attemptID && mintEpoch == other.mintEpoch
        }
    }

    struct Native {
        let transfer: Transfer
        let session: Downloads.Session
        let state: Downloads.State
    }

    static let replayActor = AuditActor(issuer: "urn:trove:recovery", subject: "browser-close-replay")
    let browserSession: RecoveryBrowserSession
    let principalID: UUID
    let transfers: [Transfer]

    var scopes: RecoveryJournalScopes { browserSession.scopes }

    var version: String {
        get throws {
            try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(self)).map { String(format: "%02x", $0) }.joined()
        }
    }

    static func sql(_ transaction: any Database) throws -> any SQLDatabase {
        guard transaction.inTransaction, let sql = transaction as? any SQLDatabase, sql.dialect.name == "postgresql" else {
            throw RecoveryGateError.unsupportedDatabase
        }
        return sql
    }

    /// Resolve the exact immutable ready attempt. The archive descriptor and session claims stay in the database.
    static func rows(
        _ session: RecoveryBrowserSession, principalID: UUID, closing: RecoveryJournalBinding, on sql: any SQLDatabase
    ) async throws -> [Native] {
        guard let epoch = Int64(exactly: closing.writerEpoch) else { throw RecoveryGateError.invalid }
        let rows = try await sql.raw("""
            SELECT t.id, t.study_id, t.export_id, t.issuer, t.subject, t.client_id, t.session_id, t.descriptor, t.state,
                f.attempt_id, f.content_descriptor, b.epoch, b.authorized_state, b.id AS binding_id
            FROM public.browser_export_transfers t
            LEFT JOIN public.study_export_jobs j ON j.id = t.export_id AND j.study_id = t.study_id
            LEFT JOIN public.study_export_files f ON f.id = j.id
            LEFT JOIN public.recovery_browser_transfers b ON b.id = t.id AND b.session_key = t.session_key
                AND b.principal_id = \(bind: principalID) AND b.study_id = t.study_id AND b.export_id = t.export_id
                AND b.attempt_id = f.attempt_id AND b.descriptor_digest = sha256(t.descriptor) AND NOT b.retired
                AND b.retirement_operation_id IS NULL AND b.confirmed_bytes = t.bytes_sent AND (b.authorized_state = t.state OR
                    (t.state = 'cancelled' AND b.authorized_state IN ('awaiting', 'streaming', 'ready')))
                AND b.environment_id = \(bind: closing.environmentID) AND b.generation = \(bind: closing.datasetGeneration)
                AND b.epoch <= \(bind: epoch)
            WHERE t.session_key = \(bind: RedactedSQLBind(value: session.key)) ORDER BY t.id FOR UPDATE OF t
            """)
            .all()
        guard try await sql.raw("""
            SELECT count(*) AS retained FROM public.recovery_browser_transfers
            WHERE session_key = \(bind: RedactedSQLBind(value: session.key)) AND NOT retired
            """)
            .first(decodingColumn: "retained", as: Int.self) == rows.count else { throw RecoveryGateError.mismatch }
        return try rows.map { row in
            let native = try Downloads.Session(row: row)
            let job = try row.decode(column: "export_id", as: UUID.self)
            let attempt = try row.decode(column: "attempt_id", as: UUID.self)
            let archive = try JSONDecoder().decode(StudyExportArchiveStorage.Descriptor.self, from: row.decode(column: "descriptor", as: Data.self))
            guard try row.decode(column: "binding_id", as: UUID?.self) != nil,
                  native.binding == session, KeycloakClientPolicy.acceptsSessionID(native.id),
                  archive.scope == .init(jobID: job, attemptID: attempt),
                  try JSONDecoder().decode(StudyExportArchiveStorage.Descriptor.self, from: row.decode(column: "content_descriptor", as: Data.self))
                    == archive, let state = try Downloads.State(rawValue: row.decode(column: "state", as: String.self)),
                  let authorized = try Downloads.State(rawValue: row.decode(column: "authorized_state", as: String.self)) else {
                throw RecoveryGateError.mismatch
            }
            let transfer = try Transfer(
                id: row.decode(column: "id", as: UUID.self),
                studyID: row.decode(column: "study_id", as: UUID.self),
                exportID: job,
                attemptID: attempt,
                mintEpoch: row.decode(column: "epoch", as: Int64.self),
                predecessor: authorized
            )
            return Native(transfer: transfer, session: native, state: state)
        }
    }

    func validate() throws {
        let ids = transfers.map(\.id)
        guard Set(ids).count == ids.count, ids == ids.sorted(by: { $0.uuidString < $1.uuidString }),
              transfers.allSatisfy({ $0.mintEpoch > 0 && $0.predecessor.cancellable }) else { throw RecoveryJournalError.invalidRecord }
    }

    func audit(context: AuditEvent.Context, on transaction: any Database) async throws -> RecoveryBrowserCloseEffect {
        let event = try AuditEvent(
            context: context, action: .browserExportSessionClosed, scope: .platform, target: .init(id: browserSession.id, version: version)
        )
        let receipt = try await AuditRepository.recordMutation(event, on: transaction)
        let sql = try Self.sql(transaction)
        guard let time = try await sql.raw("""
            SELECT (extract(epoch FROM occurred_at) * 1000000)::bigint AS micros FROM public.audit_events WHERE id = \(bind: receipt.id)
            """)
            .first(decodingColumn: "micros", as: Int64.self) else { throw RecoveryGateError.mismatch }
        return .init(auditID: receipt.id, effectiveAtMicroseconds: time)
    }
}


extension StudyExportBrowserDownloads.State {
    var cancellable: Bool { self == .awaiting || self == .streaming || self == .ready }
}
