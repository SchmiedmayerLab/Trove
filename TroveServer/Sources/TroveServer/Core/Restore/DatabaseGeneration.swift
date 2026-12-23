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


/// The identity of the data in the database. A deployment that can be restored configures the generation it serves; a
/// restored or recreated database holds another one or none and is refused until `restore reconcile` has run.
struct DatabaseGeneration: Equatable, Sendable {
    enum Failure: Error, Equatable, CustomStringConvertible {
        case invalidConfiguration
        case notConfigured
        case missing(configured: DatabaseGeneration)
        case different(configured: DatabaseGeneration, stored: UUID)

        var description: String {
            switch self {
            case .invalidConfiguration:
                "\(DatabaseGeneration.variable) must be a lowercase UUID other than the all-zero one."
            case .notConfigured:
                "\(DatabaseGeneration.variable) is required."
            case .missing(let configured):
                "The database has no generation; \(configured) is configured. Run restore reconcile before serving it."
            case let .different(configured, stored):
                "The database has generation \(stored.uuidString.lowercased()); \(configured) is configured. Run restore reconcile before serving it."
            }
        }
    }

    static let variable = "TROVE_DATABASE_GENERATION"

    let id: UUID

    /// The generation the environment names, or nil without the variable, which turns the check off.
    static func configured(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> DatabaseGeneration? {
        guard let value = environment[variable] else {
            return nil
        }
        guard let id = UUID(uuidString: value), id.uuidString.lowercased() == value, value.contains(where: { $0 != "0" && $0 != "-" }) else {
            throw Failure.invalidConfiguration
        }
        return .init(id: id)
    }

    static func stored(on database: any Database) async throws -> UUID? {
        guard let sql = database as? any SQLDatabase else { throw AuditError.unsupportedDatabase }
        return try await sql.raw("SELECT id FROM database_generation").first()?.decode(column: "id", as: UUID.self)
    }

    func requireStored(on database: any Database) async throws {
        guard let stored = try await Self.stored(on: database) else { throw Failure.missing(configured: self) }
        guard stored == id else { throw Failure.different(configured: self, stored: stored) }
    }
}


extension DatabaseGeneration: CustomStringConvertible {
    var description: String { id.uuidString.lowercased() }
}
