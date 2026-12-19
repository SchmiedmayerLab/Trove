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


extension GroupRepository {
    /// Serializes a check of team names with every write of the `groups` table until the transaction ends. Ordinary
    /// reads continue.
    static func lockNames(on transaction: any Database) async throws {
        guard transaction.inTransaction else { throw AuditError.transactionRequired }
        guard let sql = transaction as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        if sql.dialect.name == "sqlite" {
            // SQLite has one writer; claim it before the transaction reads.
            try await sql.raw("UPDATE groups SET id = id WHERE 1 = 0").run()
        } else {
            try await TeamRows.requireReadCommitted(on: sql)
            try await sql.raw("LOCK TABLE groups IN SHARE ROW EXCLUSIVE MODE").run()
        }
    }

    /// Refuses a name that equals the name of another team in Unicode NFC. Call after `lockNames`.
    static func requireAvailable(name: String, on transaction: any Database, except groupID: UUID? = nil) async throws {
        var query = Group.query(on: transaction)
        if let groupID {
            query = query.filter(\.$id != groupID)
        }
        let names = try await query.all(\.$name)
        guard !names.contains(where: { TeamSettings.collide($0, name) }) else {
            throw ServerError.conflict("A team with this name exists")
        }
    }

    /// A page of all teams in ascending ID order.
    func page(after: UUID?, limit: Int) async throws -> (teams: [Group], next: UUID?) {
        var query = Group.query(on: database).sort(\.$id).limit(limit + 1)
        if let after {
            query = query.filter(\.$id > after)
        }
        let rows = try await query.all()
        let teams = Array(rows.prefix(limit))
        return (teams, rows.count > limit ? teams.last?.id : nil)
    }
}
