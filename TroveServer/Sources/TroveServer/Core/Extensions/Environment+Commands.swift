//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Vapor


extension Environment {
    // Use the parsed command position, never an option value that happens to match a command.
    var isServing: Bool {
        let commands = [
            "migrate", "revert", CleanupArtifactsCommand.name, CreateSourceIdentityKeyringCommand.name, TaskObservationDrainCommand.name
        ]
        return !commands.contains(commandInput.arguments.first ?? "serve")
    }

    /// Whether this process ends after one command. `reverse-retraction` otherwise uses the configuration of a server.
    var runsOneCommand: Bool {
        !isServing || commandInput.arguments.first == ReverseRetractionCommand.name
    }

    var isArtifactCleanup: Bool {
        commandInput.arguments.first == CleanupArtifactsCommand.name
    }

    var isTaskObservationDrain: Bool {
        commandInput.arguments.first == TaskObservationDrainCommand.name
    }

    var isDatabaseMigration: Bool {
        ["migrate", "revert"].contains(commandInput.arguments.first ?? "serve")
    }
}
