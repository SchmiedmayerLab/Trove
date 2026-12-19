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


final class GroupRepository: Module, Sendable {
    let database: any Database

    init(database: any Database) {
        self.database = database
    }

    func find(id: UUID) async throws -> Group? {
        try await Group.find(id, on: database)
    }

    func find(ids: [UUID]) async throws -> [Group] {
        guard !ids.isEmpty else {
            return []
        }
        return try await Group.query(on: database).filter(\.$id ~~ ids).sort(\.$name).all()
    }
}
