//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import Foundation
import Grove
import SQLKit


final class GroupRepository: Module, Sendable {
    let database: any Database

    init(database: any Database) {
        self.database = database
    }

    func find(id: UUID) async throws -> Group? {
        try await Group.find(id, on: database)
    }

    /// Returns false when another UUID owns the requested name.
    func syncGroupIfNameAvailable(id: UUID, name: String) async throws -> Bool {
        try await database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw ServerError.unexpectedError }
            if transaction is any PostgresDatabase {
                // Serialize the name check with all group writes. Ordinary reads can continue.
                try await sql.raw("LOCK TABLE groups IN SHARE ROW EXCLUSIVE MODE").run()
            } else if !(transaction is any SQLiteDatabase) {
                throw ServerError.unexpectedError
            }
            let now = Date()
            // SQLite takes its writer lock on this first statement, before any separate read.
            try await sql.raw("""
                UPDATE groups SET name = \(bind: name), updated_at = \(bind: now)
                WHERE id = \(bind: id) AND name <> \(bind: name)
                    AND NOT EXISTS (SELECT 1 FROM groups WHERE name = \(bind: name))
                """)
                .run()
            try await sql.raw("""
                INSERT INTO groups (id, name, icon, created_at, updated_at)
                VALUES (\(bind: id), \(bind: name), 'tree-pine', \(bind: now), \(bind: now))
                ON CONFLICT DO NOTHING
                """)
                .run()
            guard let row = try await sql.raw("SELECT id FROM groups WHERE name = \(bind: name)").first() else {
                throw ServerError.unexpectedError
            }
            return try row.decode(column: "id", as: UUID.self) == id
        }
    }

    func findByNames(_ names: [String]) async throws -> [Group] {
        try await Group.query(on: database).filter(\.$name ~~ names).all()
    }

    @discardableResult
    func create(_ group: Group) async throws -> Group {
        try await group.save(on: database)
        return group
    }

    func update(_ group: Group) async throws -> Group {
        try await group.update(on: database)
        return group
    }

    func delete(id: UUID) async throws -> Bool {
        guard let group = try await Group.find(id, on: database) else {
            return false
        }

        try await group.delete(on: database)
        return true
    }
}
