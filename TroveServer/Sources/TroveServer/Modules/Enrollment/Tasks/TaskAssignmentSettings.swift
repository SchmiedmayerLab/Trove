//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Grove


/// How many days ahead, from the start of today in the enrollment time zone, task occurrences are assigned.
final class TaskAssignmentSettings: Module, Sendable {
    enum ConfigurationError: Error { case invalidHorizon }

    static let defaultHorizonDays = 60
    static let horizonDayRange = 1...366
    let horizonDays: Int

    init(horizonDays: Int = TaskAssignmentSettings.defaultHorizonDays) throws {
        guard Self.horizonDayRange.contains(horizonDays) else { throw ConfigurationError.invalidHorizon }
        self.horizonDays = horizonDays
    }

    convenience init(days: String?) throws {
        guard let days else {
            try self.init()
            return
        }
        guard let value = Int(days) else { throw ConfigurationError.invalidHorizon }
        try self.init(horizonDays: value)
    }
}
