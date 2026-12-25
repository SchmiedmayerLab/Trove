// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit


extension StudyExportBrowserDownloads {
    @TaskLocal static var waitForReleasePoll: @Sendable () async throws -> Void = {
        try await Task.sleep(for: .milliseconds(250))
    }

    static func reap(on sql: any SQLDatabase) async throws {
        let now = now(on: sql)
        try await sql.raw("""
            DELETE FROM browser_export_transfers WHERE expires_at <= \(now) AND id IN (
                SELECT id FROM browser_export_transfers WHERE expires_at <= \(now) ORDER BY expires_at, id LIMIT 128)
            """)
                .run()
        try await sql.raw("""
            DELETE FROM browser_export_session_fences WHERE expires_at <= \(now) AND session_key IN (
                SELECT s.session_key FROM browser_export_session_fences s
                WHERE s.expires_at <= \(now) AND NOT EXISTS (
                    SELECT 1 FROM browser_export_transfers t WHERE t.session_key = s.session_key)
                ORDER BY s.expires_at, s.session_key LIMIT 128)
            """)
                .run()
    }

    /// The latest expiry of the tokens with which this session was authorized for the transfer.
    func tokenExpiry(_ id: UUID) async throws -> Date {
        let sql = try sql
        let row = try await sql.raw("""
            SELECT token_expires_at FROM browser_export_transfers
            WHERE id = \(bind: id) AND state IN ('streaming', 'released') AND expires_at > \(Self.now(on: sql))
            """)
                .first()
        guard let row else { throw CancellationError() }
        return try Date(timeIntervalSince1970: row.decode(column: "token_expires_at", as: Double.self))
    }

    func checkStreaming(_ id: UUID) async throws {
        try Task.checkCancellation()
        guard try await streamState(id) == .streaming else { throw CancellationError() }
    }

    func sent(_ count: Int, id: UUID) async throws {
        let sql = try sql
        let row = try await sql.raw("""
            UPDATE browser_export_transfers SET bytes_sent = bytes_sent + \(bind: count)
            WHERE id = \(bind: id) AND state = 'streaming' AND expires_at > \(Self.now(on: sql)) RETURNING id
            """)
                .first()
        guard row != nil else { throw CancellationError() }
    }

    func finishSending(_ byteCount: UInt64, id: UUID) async throws {
        guard let total = Int64(exactly: byteCount) else { throw StudyExportArchiveStorage.Failure.integrityMismatch }
        let sql = try sql
        // Record the verified archive length so repeated accounting cannot add the tail twice.
        let row = try await sql.raw("""
            UPDATE browser_export_transfers SET bytes_sent = \(bind: total)
            WHERE id = \(bind: id) AND state = 'released' AND bytes_sent <= \(bind: total)
                AND expires_at > \(Self.now(on: sql)) RETURNING id
            """)
                .first()
        guard row != nil else { throw CancellationError() }
    }

    func waitForRelease(id: UUID) async throws {
        let sql = try sql
        let now = Self.now(on: sql)
        let row = try await sql.raw("""
            UPDATE browser_export_transfers SET state = 'ready', expires_at = \(now) + \(bind: configuration.idleSeconds)
            WHERE id = \(bind: id) AND state = 'streaming' AND expires_at > \(now) RETURNING id
            """)
                .first()
        guard row != nil else { throw CancellationError() }
        let clock = ContinuousClock()
        var lastAnswer = clock.now
        while true {
            try Task.checkCancellation()
            let state: State?
            do {
                state = try await streamState(id)
                lastAnswer = clock.now
            } catch where ServerError.isTemporary(error) && clock.now - lastAnswer < .seconds(configuration.releaseSeconds) {
                // The release can still succeed once the database answers, and only this response has the rest of the archive.
                try await Self.waitForReleasePoll()
                continue
            }
            switch state {
            case .released:
                return
            case .ready:
                try await Self.waitForReleasePoll()
            default:
                throw CancellationError()
            }
        }
    }

    func fail(_ id: UUID) async {
        try? await end(id, state: .failed)
    }

    func end(_ id: UUID, state: State) async throws {
        let sql = try sql
        try await sql.raw("""
            UPDATE browser_export_transfers SET state = \(bind: state.rawValue)
            WHERE id = \(bind: id) AND state IN ('awaiting', 'streaming', 'ready') AND expires_at > \(Self.now(on: sql))
            """)
                .run()
    }

    private func streamState(_ id: UUID) async throws -> State? {
        let sql = try sql
        return try await sql.raw("""
            SELECT state FROM browser_export_transfers WHERE id = \(bind: id) AND expires_at > \(Self.now(on: sql))
            """)
                .first()
                .map(state)
    }
}
