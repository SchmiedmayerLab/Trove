//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit


/// The people recorded when they call the invitation acceptance after signing in: the identity that invitations name,
/// a verified email address and the display name. Member lists show them, removals revoke invitations by them, and the
/// invitation form completes them. A row is removed 365 days after the last sign-in.
enum ResearcherIdentityRepository {
    struct Person: Sendable, Equatable {
        let displayName: String?
        let identity: String
        let email: String?
    }

    /// Rows whose last sign-in is older than this are removed.
    static let retention: TimeInterval = 365 * 86_400

    /// Records the caller, or refreshes the row of an earlier sign-in. The time comes from the database's clock.
    static func record(_ actor: AuditActor, as person: Person, kind: TeamInvitationSettings.Kind, on database: any Database) async throws {
        let sql = try sqlDatabase(database)
        let now = try await TeamRows.currentTime(on: sql)
        let identity = person.identity
        let email = person.email.flatMap { (1...254).contains($0.utf8.count) ? $0 : nil }
        let name = person.displayName.flatMap { (1...255).contains($0.utf8.count) ? $0 : nil }
        let latest: SQLQueryString = sql.dialect.name == "sqlite"
            ? "max(excluded.last_seen_at, researcher_identities.last_seen_at)"
            : "GREATEST(excluded.last_seen_at, researcher_identities.last_seen_at)"
        try await sql.raw("""
            INSERT INTO researcher_identities (issuer, subject, identity_kind, identity, email, display_name, first_seen_at, last_seen_at)
            VALUES (\(bind: actor.issuer), \(bind: actor.subject), \(bind: kind.rawValue), \(bind: identity), \(bind: email), \(bind: name),
                \(bind: now), \(bind: now))
            ON CONFLICT (issuer, subject) DO UPDATE SET identity_kind = excluded.identity_kind, identity = excluded.identity,
                email = excluded.email, display_name = excluded.display_name, last_seen_at = \(latest)
            """)
            .run()
    }

    /// Whether someone with this identity has signed in.
    static func isKnown(_ identity: String, kind: TeamInvitationSettings.Kind, on database: any Database) async throws -> Bool {
        let row = try await sqlDatabase(database).raw("""
            SELECT 1 AS known FROM researcher_identities WHERE identity_kind = \(bind: kind.rawValue) AND identity = \(bind: identity) LIMIT 1
            """)
            .first()
        return row != nil
    }

    /// Up to ten people of the identity kind whose identity or email address starts with the query, or whose display
    /// name contains it, ignoring case, most recently signed in first. The query is lowercase ASCII.
    static func candidates(matching query: String, kind: TeamInvitationSettings.Kind, on database: any Database) async throws -> [Person] {
        let escaped = query.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        return try await sqlDatabase(database).raw("""
            SELECT display_name, identity, email FROM researcher_identities
            WHERE identity_kind = \(bind: kind.rawValue)
                AND (identity LIKE \(bind: escaped + "%") ESCAPE '\\' OR lower(email) LIKE \(bind: escaped + "%") ESCAPE '\\'
                    OR lower(display_name) LIKE \(bind: "%" + escaped + "%") ESCAPE '\\')
            ORDER BY last_seen_at DESC, issuer, subject LIMIT 10
            """)
            .all()
            .map { row in
                Person(
                    displayName: try row.decode(column: "display_name", as: String?.self),
                    identity: try row.decode(column: "identity", as: String.self),
                    email: try row.decode(column: "email", as: String?.self)
                )
            }
    }

    /// Removes the rows whose last sign-in is older than the retention.
    static func purge(on database: any Database, now: Date = Date()) async throws {
        try await sqlDatabase(database).raw("""
            DELETE FROM researcher_identities WHERE last_seen_at < \(bind: now.addingTimeInterval(-retention))
            """)
            .run()
    }

    private static func sqlDatabase(_ database: any Database) throws -> any SQLDatabase {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        return sql
    }
}
