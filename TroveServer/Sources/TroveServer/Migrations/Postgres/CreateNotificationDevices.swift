//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentSQL


/// Push tokens that request a content-free collection refresh. A token belongs to one account at a time.
struct CreateNotificationDevices: AsyncMigration {
    func prepare(on database: any Database) async throws {
        try await database.schema("notification_devices")
            .id()
            .field("participant_id", .uuid, .required, .references("participants", "id", onDelete: .cascade))
            .field("device_token", .string, .required, .sql(unsafeRaw: "CHECK (length(device_token) BETWEEN 16 AND 200)"))
            .field("registered_at", .datetime, .required)
            .unique(on: "device_token")
            .create()
    }

    func revert(on database: any Database) async throws {
        try await database.schema("notification_devices").delete()
    }
}
