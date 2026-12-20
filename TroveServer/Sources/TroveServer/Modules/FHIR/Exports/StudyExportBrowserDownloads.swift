// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import SQLKit


/// Each attachment owns its stream locally. Grants, progress and release decisions are shared in the primary database.
struct StudyExportBrowserDownloads: Sendable {
    struct Target: Equatable, Sendable {
        let study: UUID
        let export: UUID
    }

    struct Archive: Equatable, Sendable {
        let bytes: Int64
        let sha256: String

        init(bytes: String, sha256: String) throws {
            guard let count = Int64(bytes), count > 0, String(count) == bytes, Self.isHexDigest(sha256) else {
                throw ServerError.badRequest("Invalid archive identity")
            }
            self.bytes = count
            self.sha256 = sha256
        }

        static func isHexDigest(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
    }

    struct Session: Equatable, Sendable {
        let issuer: String
        let subject: String
        let client: String
        let id: String

        var actor: AuditActor { .init(issuer: issuer, subject: subject) }

        var key: String { binding.key }

        var binding: RecoveryBrowserSession {
            let identity = [issuer, subject, client, id].map { "\($0.utf8.count):\($0)" }.joined()
            return RecoveryBrowserSession(identity: identity)
        }

        init(_ actor: AuthContext) throws {
            guard actor.clientAccess == .interactive, let client = actor.executingClientID, let id = actor.sessionID,
                  KeycloakClientPolicy.acceptsSessionID(id), let expires = actor.tokenExpiresAt, expires > Date() else {
                throw ServerError.forbidden
            }
            self.issuer = actor.issuer
            self.subject = actor.subject
            self.client = client
            self.id = id
        }

        init(row: any SQLRow) throws {
            issuer = try row.decode(column: "issuer", as: String.self)
            subject = try row.decode(column: "subject", as: String.self)
            client = try row.decode(column: "client_id", as: String.self)
            id = try row.decode(column: "session_id", as: String.self)
        }
    }

    struct Configuration: Sendable {
        var recovery: RecoveryMembershipMode = .inactive
        var idleSeconds: Double = 90
        var identity: StudyExportWorkerLoop.Identity?
        var authorizeSession: @Sendable (Session) async throws -> Void = { _ in throw ServerError.forbidden }
    }

    enum State: String, Codable, Sendable {
        case awaiting, streaming, ready, released, failed, cancelled
    }

    struct Grant: Sendable {
        let id: UUID
        let capability: String
    }

    struct Redemption: Equatable, Sendable {
        let id: UUID
        let session: Session
        let target: Target
        let writer: RecoveryJournalBinding?
        let scopes: RecoveryGateScopes?
        let tokenExpiry: Date
        let descriptor: StudyExportArchiveStorage.Descriptor
    }

    struct Progress: Sendable {
        let state: State
        let bytesSent: Int64
    }

    // A fixed live Keycloak session-age limit lets us safely reap even a fence for
    // a session that remains active outside Trove. An extra hour covers the handoff.
    static let maximumSessionAge: TimeInterval = 24 * 60 * 60
    private static let fenceRetention: TimeInterval = maximumSessionAge + 60 * 60

    let database: any Database
    let configuration: Configuration

    var sql: any SQLDatabase {
        get throws {
            guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
            return sql
        }
    }

    static func now(on sql: any SQLDatabase) -> SQLQueryString {
        sql.dialect.name == "sqlite"
            ? "((julianday('now') - 2440587.5) * 86400)"
            : "EXTRACT(EPOCH FROM clock_timestamp())::double precision"
    }

    /// One write locks the session on either database. PostgreSQL releases this row
    /// lock at commit. SQLite serializes the write with the fixture's other transactions.
    static func lock(_ session: RecoveryBrowserSession, close: Bool, on sql: any SQLDatabase) async throws -> Bool {
        let now = now(on: sql)
        let row = try await sql.raw("""
            INSERT INTO browser_export_session_fences (session_key, closed, expires_at)
            VALUES (\(bind: RedactedSQLBind(value: session.key)), \(bind: close), \(now) + \(bind: fenceRetention))
            ON CONFLICT (session_key) DO UPDATE SET
                closed = browser_export_session_fences.closed OR excluded.closed,
                expires_at = CASE WHEN excluded.closed AND NOT browser_export_session_fences.closed
                    AND excluded.expires_at > browser_export_session_fences.expires_at
                    THEN excluded.expires_at ELSE browser_export_session_fences.expires_at END
            RETURNING closed
            """)
                .first()
        guard let row else { throw ServerError.unexpectedError }
        return try row.decode(column: "closed", as: Bool.self)
    }

    /// Redemption and release require the original fence. Only mint and close may create one.
    static func lockOpen(_ session: Session, on sql: any SQLDatabase) async throws -> Bool {
        try await sql.raw("""
            UPDATE browser_export_session_fences SET closed = closed
            WHERE session_key = \(bind: RedactedSQLBind(value: session.key)) AND NOT closed RETURNING closed
            """)
            .all().count == 1
    }

    static func transactionSQL(_ database: any Database) async throws -> any SQLDatabase {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        if sql.dialect.name == "postgresql" {
            try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
        }
        return sql
    }

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func cancelSession(_ session: RecoveryBrowserSession, on sql: any SQLDatabase) async throws {
        _ = try await lock(session, close: true, on: sql)
        try await sql.raw("""
            UPDATE browser_export_transfers SET state = 'cancelled'
            WHERE session_key = \(bind: RedactedSQLBind(value: session.key)) AND state IN ('awaiting', 'streaming', 'ready')
            """)
            .run()
    }

    func verifySession(_ session: Session) async throws {
        try await configuration.authorizeSession(session)
        try Task.checkCancellation()
    }

    func mint(target: Target, actor: AuthContext, descriptor: StudyExportArchiveStorage.Descriptor) async throws -> Grant {
        let session = try Session(actor)
        guard descriptor.scope.jobID == target.export, let tokenExpiry = actor.tokenExpiresAt else { throw ServerError.forbidden }
        let data = try JSONEncoder().encode(descriptor)
        var random = SystemRandomNumberGenerator()
        let capability = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &random)) }.joined()
        let id = UUID()
        return try await database.transaction { database in
            let sql = try await Self.transactionSQL(database)
            let gate = admission(session, target: target)
            let scopes = try await gate.begin(on: sql)
            guard try await !Self.lock(session.binding, close: false, on: sql) else { throw ServerError.forbidden }
            try await insertGrant(id, target: target, session: session, tokenExpiry: tokenExpiry, capability: capability, data: data, on: sql)
            let transfer = Redemption(
                id: id, session: session, target: target, writer: writer, scopes: scopes, tokenExpiry: tokenExpiry, descriptor: descriptor
            )
            try await protect(transfer, scopes: scopes, on: sql)
            try await gate.finish(scopes, on: sql)
            return Grant(id: id, capability: capability)
        }
    }

    // swiftlint:disable:next function_parameter_count
    private func insertGrant(
        _ id: UUID, target: Target, session: Session, tokenExpiry: Date, capability: String, data: Data, on sql: any SQLDatabase
    ) async throws {
        let now = Self.now(on: sql)
        let row = try await sql.raw("""
            SELECT COUNT(*) AS retained, COUNT(CASE WHEN state IN ('awaiting', 'streaming', 'ready') THEN 1 END) AS active
            FROM browser_export_transfers WHERE session_key = \(bind: RedactedSQLBind(value: session.key)) AND expires_at > \(now)
            """)
                .first()
        guard let row, try row.decode(column: "active", as: Int.self) < 4, try row.decode(column: "retained", as: Int.self) < 16 else {
            throw ServerError(status: .serviceUnavailable, title: "Browser Downloads Busy", detail: "Try again later")
        }
        let epoch = tokenExpiry.timeIntervalSince1970
        try Task.checkCancellation()
        let saved = try await sql.raw("""
            INSERT INTO browser_export_transfers (id, study_id, export_id, session_key, issuer, subject, client_id, session_id,
                token_expires_at, capability_hash, descriptor, state, expires_at)
            SELECT \(bind: id), \(bind: target.study), \(bind: target.export), \(bind: RedactedSQLBind(value: session.key)),
                \(bind: RedactedSQLBind(value: session.issuer)), \(bind: RedactedSQLBind(value: session.subject)),
                \(bind: RedactedSQLBind(value: session.client)), \(bind: RedactedSQLBind(value: session.id)), \(bind: epoch),
                \(bind: RedactedSQLBind(value: Self.digest(capability))),
                \(bind: RedactedSQLBind(value: data)), 'awaiting', \(now) + \(bind: configuration.idleSeconds)
            WHERE \(bind: epoch) > \(now) RETURNING id
            """)
                .first()
        guard saved != nil else { throw ServerError.forbidden }
    }

    func closeSession(_ actor: AuthContext) async throws {
        let session = try Session(actor)
        if case .active(let runtime) = configuration.recovery {
            try await RecoveryBrowserClose.close(actor, runtime: runtime)
            return
        }
        try await database.transaction { database in
            let sql = try await Self.transactionSQL(database)
            guard try await RecoveryWithdrawal.inactive(on: sql) else { throw RecoveryGateError.inactive }
            try await Self.cancelSession(session.binding, on: sql)
        }
    }
}


extension StudyExportBrowserDownloads {
    func progress(target: Target, id: UUID, actor: AuthContext) async throws -> Progress {
        let session = try Session(actor)
        return try await database.transaction { database in
            let sql = try await Self.transactionSQL(database)
            let gate = admission(session, target: target)
            let scopes = try await gate.begin(on: sql)
            if writer != nil, try await !Self.lockOpen(session, on: sql) { throw ServerError.forbidden }
            let (transfer, progress) = try await load(target, id: id, session: session, scopes: scopes, on: sql)
            try await authorize(transfer, scopes: scopes, state: progress.state, on: sql)
            if progress.state == .streaming {
                let now = Self.now(on: sql)
                try await sql.raw("""
                    UPDATE browser_export_transfers SET expires_at = \(now) + \(bind: configuration.idleSeconds)
                    WHERE id = \(bind: id) AND expires_at > \(now) AND token_expires_at > \(now)
                    """)
                    .run()
            }
            try await gate.finish(scopes, on: sql)
            return progress
        }
    }

    func pendingRelease(target: Target, id: UUID, actor: AuthContext) async throws -> Redemption {
        let session = try Session(actor)
        return try await database.transaction { database in
            let sql = try await Self.transactionSQL(database)
            let gate = admission(session, target: target)
            let scopes = try await gate.begin(on: sql)
            let open = try await Self.lockOpen(session, on: sql)
            let (transfer, progress) = try await load(target, id: id, session: session, scopes: scopes, on: sql)
            guard open, progress.state == .ready else { throw ServerError.conflict("Browser archive is not ready for release") }
            try await authorize(transfer, scopes: scopes, state: .ready, on: sql)
            try await gate.finish(scopes, on: sql)
            return transfer
        }
    }

    /// The caller already acquired the full recovery scope set before any native owner lock.
    func acceptRelease(_ expected: Redemption, actor: AuthContext, on sql: any SQLDatabase) async throws {
        guard (sql as? any Database)?.inTransaction == true else { throw AuditError.transactionRequired }
        let session = try Session(actor)
        guard session.binding == expected.session.binding else { throw ServerError.forbidden }
        try await verifySession(session)
        let gate = admission(session, target: expected.target)
        let scopes = expected.scopes
        try await gate.finish(scopes, on: sql)
        guard try await Self.lockOpen(session, on: sql) else { throw ServerError.conflict("Browser download session is closed") }
        let (transfer, progress) = try await load(expected.target, id: expected.id, session: session, scopes: scopes, on: sql)
        guard transfer == expected, progress.state == .ready, let expiry = actor.tokenExpiresAt else { throw ServerError.forbidden }
        try await authorize(transfer, scopes: scopes, state: .released, on: sql, correlation: actor.auditContext.correlationID)
        let now = Self.now(on: sql)
        try Task.checkCancellation()
        guard try await sql.raw("""
            UPDATE browser_export_transfers SET state = 'released', expires_at = \(now) + \(bind: configuration.idleSeconds)
            WHERE id = \(bind: expected.id) AND state = 'ready' AND expires_at > \(now) AND token_expires_at > \(now)
                AND \(bind: expiry.timeIntervalSince1970) > \(now) RETURNING id
            """)
            .all().count == 1 else { throw ServerError.conflict("Browser archive is not ready for release") }
        try await gate.finish(scopes, on: sql)
    }

    func state(_ row: any SQLRow) throws -> State {
        guard let value = try State(rawValue: row.decode(column: "state", as: String.self)) else { throw ServerError.unexpectedError }
        return value
    }

    func descriptor(_ row: any SQLRow) throws -> StudyExportArchiveStorage.Descriptor {
        try JSONDecoder().decode(StudyExportArchiveStorage.Descriptor.self, from: row.decode(column: "descriptor", as: Data.self))
    }
}
