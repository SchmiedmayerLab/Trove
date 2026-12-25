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

        fileprivate static func isHexDigest(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
    }

    struct Session: Equatable, Sendable {
        let issuer: String
        let subject: String
        let client: String
        let id: String

        var actor: AuditActor { .init(issuer: issuer, subject: subject) }

        var key: String {
            let identity = [issuer, subject, client, id].map { "\($0.utf8.count):\($0)" }.joined()
            return StudyExportBrowserDownloads.digest(identity)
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

        fileprivate init(row: any SQLRow) throws {
            issuer = try row.decode(column: "issuer", as: String.self)
            subject = try row.decode(column: "subject", as: String.self)
            client = try row.decode(column: "client_id", as: String.self)
            id = try row.decode(column: "session_id", as: String.self)
        }
    }

    struct Configuration: Sendable {
        var idleSeconds: Double = 90
        /// How long a ready transfer lasts after each request to release it. The authorization has to end within this time, and an
        /// abandoned transfer expires after it.
        var releaseSeconds: Double = 15 * 60
        var identity: StudyExportWorkerLoop.Identity?
        var authorizeSession: @Sendable (Session) async throws -> Void = { _ in throw ServerError.forbidden }
    }

    enum State: String, Sendable {
        case awaiting, streaming, ready, released, failed, cancelled
    }

    struct Grant: Sendable {
        let id: UUID
        let capability: String
    }

    struct Redemption: Sendable {
        let id: UUID
        let session: Session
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

    /// The later of the stored token expiry and this one. Requests of one session can arrive out of order.
    private static func later(_ expiry: Date) -> SQLQueryString {
        let epoch = expiry.timeIntervalSince1970
        return "CASE WHEN token_expires_at < \(bind: epoch) THEN \(bind: epoch) ELSE token_expires_at END"
    }

    /// One write locks the session on either database. PostgreSQL releases this row
    /// lock at commit. SQLite serializes the write with the fixture's other transactions.
    private static func lock(_ session: Session, close: Bool, on sql: any SQLDatabase) async throws -> Bool {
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

    private static func transactionSQL(_ database: any Database) async throws -> any SQLDatabase {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        if sql.dialect.name == "postgresql" {
            try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
        }
        return sql
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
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
            guard try await !Self.lock(session, close: false, on: sql) else { throw ServerError.forbidden }
            try await insertGrant(id, target: target, session: session, tokenExpiry: tokenExpiry, capability: capability, data: data, on: sql)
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

    func redeem(target: Target, capability: String) async throws -> Redemption {
        guard Archive.isHexDigest(capability) else { throw ServerError.forbidden }
        let sql = try sql
        let now = Self.now(on: sql)
        let row = try await sql.raw("""
            UPDATE browser_export_transfers SET state = 'streaming', expires_at = \(now) + \(bind: configuration.idleSeconds)
            WHERE capability_hash = \(bind: RedactedSQLBind(value: Self.digest(capability))) AND study_id = \(bind: target.study)
                AND export_id = \(bind: target.export) AND state = 'awaiting' AND expires_at > \(now) AND token_expires_at > \(now)
            RETURNING id, issuer, subject, client_id, session_id, token_expires_at, descriptor
            """)
                .first()
        guard let row else { throw ServerError.forbidden }
        return try Redemption(
            id: row.decode(column: "id", as: UUID.self),
            session: .init(row: row),
            tokenExpiry: Date(timeIntervalSince1970: row.decode(column: "token_expires_at", as: Double.self)),
            descriptor: descriptor(row)
        )
    }

    func cancel(target: Target, capability: String) async throws {
        guard Archive.isHexDigest(capability) else { throw ServerError.forbidden }
        let sql = try sql
        let now = Self.now(on: sql)
        let row = try await sql.raw("""
            SELECT id FROM browser_export_transfers
            WHERE capability_hash = \(bind: RedactedSQLBind(value: Self.digest(capability))) AND study_id = \(bind: target.study)
                AND export_id = \(bind: target.export) AND expires_at > \(now)
            """)
                .first()
        guard let row else { throw ServerError.forbidden }
        try await end(row.decode(column: "id", as: UUID.self), state: .cancelled)
    }

    func closeSession(_ actor: AuthContext) async throws {
        let session = try Session(actor)
        try await database.transaction { database in
            let sql = try await Self.transactionSQL(database)
            _ = try await Self.lock(session, close: true, on: sql)
            try await sql.raw("""
                UPDATE browser_export_transfers SET state = 'cancelled'
                WHERE session_key = \(bind: RedactedSQLBind(value: session.key)) AND state IN ('awaiting', 'streaming', 'ready')
                """)
                    .run()
        }
    }

    /// The caller has verified the session and its access. The attachment then continues with the later expiry of its tokens.
    func progress(target: Target, id: UUID, actor: AuthContext) async throws -> Progress {
        let sql = try sql
        let now = Self.now(on: sql)
        let key = try Session(actor).key
        guard let expiry = actor.tokenExpiresAt else { throw ServerError.forbidden }
        try await sql.raw("""
            UPDATE browser_export_transfers SET expires_at = \(now) + \(bind: configuration.idleSeconds),
                token_expires_at = \(Self.later(expiry))
            WHERE id = \(bind: id) AND session_key = \(bind: RedactedSQLBind(value: key)) AND study_id = \(bind: target.study)
                AND export_id = \(bind: target.export) AND state = 'streaming' AND expires_at > \(now)
            """)
                .run()
        let row = try await owned(target, id: id, sessionKey: key)
        return try Progress(state: state(row), bytesSent: row.decode(column: "bytes_sent", as: Int64.self))
    }
}


extension StudyExportBrowserDownloads {
    /// Keeps the transfer for the authorization that follows, which can take longer than a transfer may stand still.
    func pendingRelease(target: Target, id: UUID, actor: AuthContext) async throws -> StudyExportArchiveStorage.Descriptor {
        let row = try await owned(target, id: id, sessionKey: Session(actor).key)
        let sql = try sql
        let now = Self.now(on: sql)
        let ready = try await sql.raw("""
            UPDATE browser_export_transfers SET expires_at = \(now) + \(bind: configuration.releaseSeconds)
            WHERE id = \(bind: id) AND state = 'ready' AND expires_at > \(now) RETURNING id
            """)
                .first()
        guard ready != nil else { throw ServerError.conflict("Browser archive is not ready for release") }
        return try descriptor(row)
    }

    /// Called inside the export authorization and disclosure audit transaction.
    func acceptRelease(target: Target, id: UUID, actor: AuthContext, on sql: any SQLDatabase) async throws {
        let session = try Session(actor)
        guard try await !Self.lock(session, close: false, on: sql) else {
            throw ServerError.conflict("Browser download session is closed")
        }
        guard let tokenExpiry = actor.tokenExpiresAt else { throw ServerError.forbidden }
        let now = Self.now(on: sql)
        try Task.checkCancellation()
        let row = try await sql.raw("""
            UPDATE browser_export_transfers SET state = 'released', expires_at = \(now) + \(bind: configuration.idleSeconds),
                token_expires_at = \(Self.later(tokenExpiry))
            WHERE id = \(bind: id) AND session_key = \(bind: RedactedSQLBind(value: session.key)) AND study_id = \(bind: target.study)
                AND export_id = \(bind: target.export) AND state = 'ready' AND expires_at > \(now) AND \(bind: tokenExpiry.timeIntervalSince1970) > \(now)
            RETURNING id
            """)
                .first()
        guard row != nil else { throw ServerError.conflict("Browser archive is not ready for release") }
    }

    private func owned(_ target: Target, id: UUID, sessionKey: String) async throws -> any SQLRow {
        let sql = try sql
        let row = try await sql.raw("""
            SELECT state, bytes_sent, descriptor FROM browser_export_transfers
            WHERE id = \(bind: id) AND session_key = \(bind: RedactedSQLBind(value: sessionKey)) AND study_id = \(bind: target.study)
                AND export_id = \(bind: target.export) AND expires_at > \(Self.now(on: sql))
            """)
                .first()
        guard let row else { throw ServerError.forbidden }
        return row
    }

    func state(_ row: any SQLRow) throws -> State {
        guard let value = try State(rawValue: row.decode(column: "state", as: String.self)) else { throw ServerError.unexpectedError }
        return value
    }

    private func descriptor(_ row: any SQLRow) throws -> StudyExportArchiveStorage.Descriptor {
        try JSONDecoder().decode(StudyExportArchiveStorage.Descriptor.self, from: row.decode(column: "descriptor", as: Data.self))
    }
}
