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
import SQLKit
import Vapor


/// The deployment's directory for the invitation form, or none.
///
/// Each search counts against the caller's allowance and is audited as `team.directory.searched` before the directory
/// is asked; the audit record names the acting identity and the team, never the query or the people found.
final class DirectoryService: Module, Sendable {
    enum Failure: Error {
        case notConfigured
        case rateLimited
        case unavailable
    }

    /// Searches and checks per person in the window; the audit record of each search is the count.
    static let allowance = 60
    static let window: TimeInterval = 60

    let directory: (any PeopleDirectory)?

    init(directory: (any PeopleDirectory)? = nil) {
        self.directory = directory
    }

    /// The directory from the `DIRECTORY_*` site values over the application's outbound TLS trust, or none without
    /// `DIRECTORY_URL`. Invalid values prevent startup.
    static func configured(for app: Application, invitations: TeamInvitationSettings) throws -> DirectoryService {
        guard let settings = try DirectorySettings.configured() else {
            return DirectoryService()
        }
        return DirectoryService(directory: try LDAPDirectory(
            settings: settings, kind: invitations.kind, tls: try app.outboundTransport.tls, group: app.eventLoopGroup
        ))
    }

    /// Admits and records one directory request of the actor, or returns false once the actor used the allowance in the
    /// window. The caller has authorized the team administration on the transaction.
    static func admit(_ context: AuditEvent.Context, kind: String, in groupID: UUID, on transaction: any Database) async throws -> Bool {
        guard let sql = transaction as? any SQLDatabase else {
            throw AuditError.unsupportedDatabase
        }
        let actor = context.actor
        if sql.dialect.name == "postgresql" {
            // Concurrent requests of one person count after each other, also across server instances.
            try await sql.raw("""
                SELECT pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(\(bind: RedactedSQLBind(value: actor.issuer + "\n" + actor.subject)), 283))
                """)
                .run()
        }
        let row = try await sql.raw("""
            SELECT count(*) AS count FROM audit_events
            WHERE action = \(bind: AuditEvent.Action.teamDirectorySearched.rawValue)
                AND actor_issuer = \(bind: RedactedSQLBind(value: actor.issuer)) AND actor_subject = \(bind: RedactedSQLBind(value: actor.subject))
                AND occurred_at > \(bind: Date().addingTimeInterval(-window))
            """)
            .first()
        guard try (row?.decode(column: "count", as: Int.self) ?? 0) < allowance else {
            return false
        }
        try await AuditRepository.recordMutation(
            .init(context: context, action: .teamDirectorySearched, scope: .group(groupID: groupID), target: .init(id: groupID, version: kind)),
            on: transaction
        )
        return true
    }
}
