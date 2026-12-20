//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Fluent
import Foundation
import SQLKit


/// A study grant of one membership of the study's team.
struct StudyAccessGrantRecord: Sendable {
    let id: UUID
    let studyID: UUID
    let groupID: UUID
    let membershipID: UUID
    let kind: AuthContext.StudyGrant
    let grantedAt: Date
    let revokedAt: Date?
}


/// Reads and writes of study grants in the lock order of `TeamRows`. Grants are
/// never deleted, so audit targets stay resolvable.
enum StudyAccessRepository {
    private static let selection: SQLQueryString = """
        SELECT id, study_id, group_id, membership_id, kind, granted_at, revoked_at FROM study_grants
        """

    /// The study's active grants in the order they were granted.
    static func active(study: UUID, on database: any Database) async throws -> [StudyAccessGrantRecord] {
        try await sqlDatabase(database).raw("""
            \(selection) WHERE study_id = \(bind: study) AND revoked_at IS NULL ORDER BY granted_at, id
            """)
            .all()
            .map(record)
    }

    /// The caller holds the team writer lock and, in recovery mode, the gate for its independently established writer.
    /// Hash that incarnation together with the grant history so even an identical restored vacancy has a new tag.
    static func principalInvestigatorTag(
        study: UUID, writer: RecoveryJournalBinding?, on transaction: any Database
    ) async throws -> PrincipalInvestigatorTag {
        let sql = try lockingDatabase(transaction)
        var digest = SHA256()
        if let writer {
            guard let epoch = Int64(exactly: writer.writerEpoch), epoch > 0,
                  sql.dialect.name == "postgresql",
                  try await sql.raw("""
                      SELECT singleton FROM public.recovery_environment WHERE active
                          AND environment_id = \(bind: writer.environmentID) AND generation = \(bind: writer.datasetGeneration)
                          AND epoch = \(bind: epoch) FOR SHARE NOWAIT
                      """)
                      .all().count == 1 else { throw RecoveryGateError.inactive }
            digest.update(data: Data("\(writer.prefix)\(epoch)\n".utf8))
        } else {
            guard try await RecoveryWithdrawal.inactive(on: sql) else { throw RecoveryGateError.inactive }
            digest.update(data: Data("inactive\n".utf8))
        }
        var current: UUID?
        var after: UUID?
        while true {
            let boundary: SQLQueryString = after.map { "AND id > \(bind: $0)" } ?? ""
            let rows = try await sql.raw("""
                SELECT id, revoked_at IS NULL AS active FROM study_grants
                WHERE study_id = \(bind: study) AND kind = 'principal-investigator' \(boundary) ORDER BY id LIMIT 128
                """)
                .all()
            guard !rows.isEmpty else { break }
            for row in rows {
                let id = try row.decode(column: "id", as: UUID.self)
                let active = try row.decode(column: "active", as: Bool.self)
                if active {
                    guard current == nil else { throw ServerError.unexpectedError }
                    current = id
                }
                digest.update(data: Data("\(id.uuidString.lowercased()):\(active ? "active" : "revoked")\n".utf8))
                after = id
            }
        }
        return .init(studyID: study, grantID: current, digest: digest.finalize().map { String(format: "%02x", $0) }.joined())
    }

    /// A grant of the study, active or revoked, without a lock.
    static func find(_ id: UUID, study: UUID, on database: any Database) async throws -> StudyAccessGrantRecord? {
        try await sqlDatabase(database).raw("\(selection) WHERE id = \(bind: id) AND study_id = \(bind: study)").first().map(record)
    }

    /// Locks a grant of the study after the team row; nil when the study has no such grant.
    static func lock(_ id: UUID, study: UUID, on transaction: any Database) async throws -> StudyAccessGrantRecord? {
        let sql = try lockingDatabase(transaction)
        let lock: SQLQueryString = sql.dialect.name == "sqlite" ? "" : "FOR UPDATE"
        return try await sql.raw("\(selection) WHERE id = \(bind: id) AND study_id = \(bind: study) \(lock)").first().map(record)
    }

    /// Locks the active grants of one kind on the study, of one membership or of all, after the team row and the
    /// membership rows.
    static func lockActive(
        study: UUID, kind: AuthContext.StudyGrant, membership: UUID?, on transaction: any Database
    ) async throws -> [StudyAccessGrantRecord] {
        let sql = try lockingDatabase(transaction)
        let lock: SQLQueryString = sql.dialect.name == "sqlite" ? "" : "FOR UPDATE"
        let holder: SQLQueryString = membership.map { "AND membership_id = \(bind: $0)" } ?? ""
        return try await sql.raw("""
            \(selection) WHERE study_id = \(bind: study) AND kind = \(bind: kind.rawValue) AND revoked_at IS NULL \(holder) ORDER BY id \(lock)
            """)
            .all()
            .map(record)
    }

    /// Inserts an active grant. The grant time comes from the database's clock.
    static func insert(
        _ kind: AuthContext.StudyGrant, study: UUID, for member: TeamMemberRecord, by actor: AuditActor, on transaction: any Database
    ) async throws -> StudyAccessGrantRecord {
        let sql = try lockingDatabase(transaction)
        let id = UUID()
        try await sql.raw("""
            INSERT INTO study_grants (id, study_id, group_id, membership_id, kind, granted_at, granted_by_issuer, granted_by_subject)
            VALUES (\(bind: id), \(bind: study), \(bind: member.groupID), \(bind: member.id), \(bind: kind.rawValue), \(TeamRows.now(on: sql)),
                \(bind: actor.issuer), \(bind: actor.subject))
            """)
            .run()
        guard let grant = try await find(id, study: study, on: transaction) else { throw ServerError.unexpectedError }
        return grant
    }

    /// Revokes an active grant. The revocation time comes from the database's clock.
    static func revoke(_ grant: StudyAccessGrantRecord, by actor: AuditActor, on transaction: any Database) async throws -> StudyAccessGrantRecord {
        let sql = try lockingDatabase(transaction)
        try await sql.raw("""
            UPDATE study_grants SET revoked_at = \(TeamRows.now(notBefore: "granted_at", on: sql)),
                revoked_by_issuer = \(bind: actor.issuer), revoked_by_subject = \(bind: actor.subject)
            WHERE id = \(bind: grant.id) AND revoked_at IS NULL
            """)
            .run()
        guard let revoked = try await find(grant.id, study: grant.studyID, on: transaction), revoked.revokedAt != nil else {
            throw ServerError.unexpectedError
        }
        return revoked
    }

    static func active(membership: UUID, on database: any Database, limit: Int? = nil) async throws -> [StudyAccessGrantRecord] {
        let bound: SQLQueryString = limit.map { "LIMIT \(bind: $0)" } ?? ""
        return try await sqlDatabase(database).raw("""
            \(selection) WHERE membership_id = \(bind: membership) AND revoked_at IS NULL ORDER BY id \(bound)
            """)
            .all()
            .map(record)
    }

    /// Locks and revokes every active grant of a membership, and returns the persisted revocations.
    static func revokeActive(membership: UUID, by actor: AuditActor, on transaction: any Database) async throws -> [StudyAccessGrantRecord] {
        let sql = try lockingDatabase(transaction)
        let lock: SQLQueryString = sql.dialect.name == "sqlite" ? "" : "FOR UPDATE"
        let grants = try await sql.raw("""
            \(selection) WHERE membership_id = \(bind: membership) AND revoked_at IS NULL ORDER BY id \(lock)
            """)
            .all()
            .map(record)
        var revoked: [StudyAccessGrantRecord] = []
        for grant in grants {
            revoked.append(try await revoke(grant, by: actor, on: transaction))
        }
        return revoked
    }

    private static func sqlDatabase(_ database: any Database) throws -> any SQLDatabase {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        return sql
    }

    private static func lockingDatabase(_ transaction: any Database) throws -> any SQLDatabase {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        return try sqlDatabase(transaction)
    }

    private static func record(_ row: any SQLRow) throws -> StudyAccessGrantRecord {
        guard let kind = AuthContext.StudyGrant(rawValue: try row.decode(column: "kind", as: String.self)) else {
            throw ServerError.unexpectedError
        }
        return .init(
            id: try row.decode(column: "id", as: UUID.self),
            studyID: try row.decode(column: "study_id", as: UUID.self),
            groupID: try row.decode(column: "group_id", as: UUID.self),
            membershipID: try row.decode(column: "membership_id", as: UUID.self),
            kind: kind,
            grantedAt: try row.decode(column: "granted_at", as: Date.self),
            revokedAt: try row.decode(column: "revoked_at", as: Date?.self)
        )
    }
}
