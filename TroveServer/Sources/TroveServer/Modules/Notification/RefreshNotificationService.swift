//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import Grove
import Logging
import SQLKit


/// Registers participant devices and asks them to refresh collection plans after a committed change.
/// A notification only wakes the app; the app fetches plans through the authenticated API.
final class RefreshNotificationService: Module, Sendable {
    typealias Schedule = @Sendable (@escaping @Sendable () async -> Void) -> Void
    static let inBackground: Schedule = { delivery in Task { await delivery() } }

    static let maximumDevices = 16

    let database: any Database
    let transport: (any RefreshNotificationTransport)?
    let logger: Logger

    private let schedule: Schedule

    init(database: any Database, transport: (any RefreshNotificationTransport)?, logger: Logger, schedule: @escaping Schedule = inBackground) {
        self.schedule = schedule
        self.database = database
        self.transport = transport
        self.logger = logger
    }

    private static func sql(_ database: any Database) throws -> any SQLDatabase {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        return sql
    }

    /// Moves a token held by another account to this one and keeps the most recent registrations.
    func register(deviceToken: String) async throws {
        let context = try AuthContext.checkIsParticipant()
        guard RefreshNotification.isValidDeviceToken(deviceToken) else {
            throw ServerError.badRequest("Provide a lowercase hexadecimal device token")
        }
        try await database.transaction { transaction in
            let participantID = try await SourceBindingService.lockParticipant(context, on: transaction)
            let sql = try Self.sql(transaction)
            try await sql.raw("""
                INSERT INTO notification_devices (id, participant_id, device_token, registered_at)
                VALUES (\(bind: UUID()), \(bind: RedactedSQLBind(value: participantID)), \(bind: RedactedSQLBind(value: deviceToken)), \(bind: Date()))
                ON CONFLICT (device_token) DO UPDATE
                SET id = excluded.id, participant_id = excluded.participant_id, registered_at = excluded.registered_at
                """)
                .run()
            let rows = try await sql.raw("""
                SELECT id FROM notification_devices WHERE participant_id = \(bind: RedactedSQLBind(value: participantID))
                ORDER BY registered_at DESC, id DESC
                """)
                .all()
            for row in rows.dropFirst(Self.maximumDevices) {
                try await sql.raw("DELETE FROM notification_devices WHERE id = \(bind: row.decode(column: "id", as: UUID.self))").run()
            }
        }
    }

    /// Call only after the change committed. Returns at once; delivery never affects the caller.
    func participantChanged(_ participantID: UUID) {
        guard transport != nil else {
            return
        }
        schedule { await self.deliver(to: participantID) }
    }

    /// Sends one notification to each registered device of the participant and removes rejected tokens.
    func deliver(to participantID: UUID) async {
        guard let transport else {
            return
        }
        do {
            let sql = try Self.sql(database)
            let rows = try await sql.raw("""
                SELECT id, device_token FROM notification_devices WHERE participant_id = \(bind: RedactedSQLBind(value: participantID))
                ORDER BY registered_at DESC LIMIT \(bind: Self.maximumDevices)
                """)
                .all()
            for row in rows {
                let id = try row.decode(column: "id", as: UUID.self)
                // A batch can wait behind a slow send. Skip a token that moved or was renewed before its turn.
                let current = try await sql.raw("SELECT id FROM notification_devices WHERE id = \(bind: id)").first()
                guard current != nil else {
                    continue
                }
                let token = try row.decode(column: "device_token", as: String.self)
                switch await transport.send(RefreshNotification(deviceToken: token)) {
                case .delivered:
                    break
                case .unregistered(let invalidatedAt):
                    try await sql.raw("""
                        DELETE FROM notification_devices WHERE id = \(bind: id) AND registered_at <= \(bind: invalidatedAt)
                        """)
                        .run()
                case .invalidDeviceToken:
                    // In-flight replies cannot remove a later registration, even for the same account and token.
                    try await sql.raw("DELETE FROM notification_devices WHERE id = \(bind: id)").run()
                case .failed:
                    logger.warning("Refresh notification failed", metadata: ["outcome": "failed"])
                }
            }
        } catch {
            logger.warning("Refresh notification skipped", metadata: ["reason": "storage-unavailable"])
        }
    }
}
