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
            "migrate", "revert", CleanupArtifactsCommand.name, CreateSourceIdentityKeyringCommand.name, TaskObservationDrainCommand.name,
            SeedTeamMembershipCommand.name, ProvisionInferenceCommand.name, RestoreCommand.name
        ]
        return !commands.contains(commandInput.arguments.first ?? "serve")
    }

    var isArtifactCleanup: Bool {
        commandInput.arguments.first == CleanupArtifactsCommand.name
    }

    var isTaskObservationDrain: Bool {
        commandInput.arguments.first == TaskObservationDrainCommand.name
    }

    /// Every command except the serving process. `reverse-retraction` runs with the serving configuration, so `isServing` includes it.
    var isOperatorCommand: Bool {
        !isServing || commandInput.arguments.first == ReverseRetractionCommand.name
    }

    var isDatabaseMigration: Bool {
        ["migrate", "revert"].contains(commandInput.arguments.first ?? "serve")
    }

    /// The operator commands that run with the schema owner's login instead of the restricted runtime login.
    var usesSchemaOwnerLogin: Bool {
        isDatabaseMigration || [ProvisionInferenceCommand.name, RestoreCommand.name].contains(commandInput.arguments.first ?? "serve")
    }
}
