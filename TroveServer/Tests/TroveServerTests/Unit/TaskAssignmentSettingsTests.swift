//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Testing
@testable import TroveServer


struct TaskAssignmentSettingsTests {
    @Test
    func defaultsToSixtyDays() throws {
        #expect(try TaskAssignmentSettings(days: nil).horizonDays == 60)
    }

    @Test(arguments: ["1", "90", "366"])
    func acceptsDaysInRange(days: String) throws {
        #expect(try TaskAssignmentSettings(days: days).horizonDays == Int(days))
    }

    @Test(arguments: ["0", "-1", "367", "30.5", "", "sixty"])
    func refusesInvalidDays(days: String) {
        #expect(throws: TaskAssignmentSettings.ConfigurationError.invalidHorizon) {
            try TaskAssignmentSettings(days: days)
        }
    }
}
