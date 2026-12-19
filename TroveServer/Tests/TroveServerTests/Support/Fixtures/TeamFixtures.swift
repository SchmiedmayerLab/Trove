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
@testable import TroveServer


/// Memberships and study grants of the test researcher, written from the group paths of the test token.
/// A path `/<team>/admin` or `/<team>/researcher` becomes a membership when the fixture creates that team, and
/// `/<team>/data-reader`, `/<team>/audit-reader` or `/<team>/principal-investigator` becomes a grant on each study the
/// fixture creates in it.
enum TeamFixtures {
    /// The subject of `TestApp.Token.researcher`.
    static let researcherSubject = "researcher-test-user"

    /// The group paths of the current test's researcher token.
    @TaskLocal static var tokenGroups: [String] = []

    private static func paths(of team: String) -> Set<String> {
        Set(tokenGroups.compactMap { path in
            guard path.hasPrefix("/") else {
                return nil
            }
            let parts = path.dropFirst().split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            return parts.count == 2 && parts[0] == team ? String(parts[1]) : nil
        })
    }

    static func recordMembership(group: Group, on database: any Database) async throws {
        let paths = paths(of: group.name)
        let role: AuthContext.GroupRole? = paths.contains("admin") ? .admin : paths.contains("researcher") ? .researcher : nil
        guard let role, let sql = database as? any SQLDatabase else {
            return
        }
        let now = Date()
        try await sql.raw("""
            INSERT INTO team_memberships (id, group_id, member_issuer, member_subject, role, created_at, updated_at)
            VALUES (\(bind: UUID()), \(bind: group.requireId()), \(bind: TestApp.researcherIssuer), \(bind: researcherSubject),
                \(bind: role.rawValue), \(bind: now), \(bind: now))
            """)
            .run()
    }

    static func recordGrants(study: Study, on database: any Database) async throws {
        guard !tokenGroups.isEmpty, let sql = database as? any SQLDatabase,
              let group = try await Group.find(study.$group.id, on: database) else {
            return
        }
        let paths = paths(of: group.name)
        let membership = try await sql.raw("""
            SELECT id FROM team_memberships
            WHERE group_id = \(bind: group.requireId()) AND member_issuer = \(bind: TestApp.researcherIssuer)
                AND member_subject = \(bind: researcherSubject) AND removed_at IS NULL
            """)
            .first(decodingColumn: "id", as: UUID.self)
        guard let membership else {
            return
        }
        for grant in AuthContext.StudyGrant.allCases where paths.contains(grant.rawValue) {
            try await sql.raw("""
                INSERT INTO study_grants (id, study_id, group_id, membership_id, kind, granted_at, granted_by_issuer, granted_by_subject)
                VALUES (\(bind: UUID()), \(bind: study.requireId()), \(bind: group.requireId()), \(bind: membership),
                    \(bind: grant.rawValue), \(bind: Date()), \(bind: TestApp.researcherIssuer), 'test-fixture')
                """)
                .run()
        }
    }
}
