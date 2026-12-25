//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import ArgumentParser
import Foundation
import TroveAPIClient


struct DelegationCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "delegation",
        abstract: "Grant, list and revoke scoped draft access for a registered client.",
        discussion: """
            A delegation lets the draft-editor client act on one study draft as you, for at most 24 hours. Managing \
            delegations requires an interactive researcher sign-in; a delegated client cannot create or revoke them.
            """,
        subcommands: [CreateDelegation.self, ListDelegations.self, RevokeDelegation.self]
    )
}


struct ListDelegations: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List one page of a study's delegations, newest first.",
        discussion: "Study administrators see every grant of the study; other researchers see only their own."
    )
    @OptionGroup var connection: ConnectionOptions
    @Option(transform: CLIInput.uuid) var study: UUID
    @Option(help: "Maximum grants on the page, from 1 to 100.") var limit: Int = 50
    @Option(help: "Opaque nextBefore from the previous page.", transform: CLIInput.uuid) var before: UUID?

    func validate() throws {
        guard (1...100).contains(limit) else {
            throw ValidationError("Grants per page must be between 1 and 100.")
        }
    }

    mutating func run() async throws {
        let client = try await connection.client()
        try CLIInput.write(try await client.listDelegations(study, limit: limit, before: before))
    }
}


struct RevokeDelegation: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "revoke",
        abstract: "Revoke a delegation; later operations with it are denied.",
        discussion: "A repeated revocation returns the original revocation time. Data already delivered is not retracted."
    )
    @OptionGroup var connection: ConnectionOptions
    @Option(transform: CLIInput.uuid) var study: UUID
    @Argument(help: "The delegation ID.", transform: CLIInput.uuid) var delegation: UUID

    mutating func run() async throws {
        let client = try await connection.client()
        try CLIInput.write(try await client.revokeDelegation(study, delegation: delegation))
    }
}


struct CreateDelegation: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "create",
        abstract: "Grant a registered client scoped access to one study draft.",
        discussion: """
            Presets: inspectStudy reads the draft and its components. editStudyDraft also edits and validates the draft. \
            No preset publishes, reads participant data, exports, manages credentials or delegates further. The grant ID \
            in the result is not a credential; the client uses it with `--delegation` and its own sign-in.
            """
    )
    @OptionGroup var connection: ConnectionOptions
    @Option(transform: CLIInput.uuid) var study: UUID
    @Option(help: "The registered client that receives the grant, for example trove-draft-editor.") var client: String
    @Option(help: "inspectStudy or editStudyDraft.") var preset: Components.Schemas.StudyDelegationPreset
    @Option(help: "Minutes until the grant expires, from 1 to 1440.") var expiresInMinutes: Int

    func validate() throws {
        guard (1...1440).contains(expiresInMinutes) else {
            throw ValidationError("The grant must expire within 1 to 1440 minutes.")
        }
        guard (1...255).contains(client.utf8.count) else {
            throw ValidationError("The client ID must have 1 to 255 bytes.")
        }
    }

    mutating func run() async throws {
        let input = Components.Schemas.StudyDelegationInput(
            clientId: client, preset: preset, expiresAt: Date().addingTimeInterval(TimeInterval(expiresInMinutes * 60))
        )
        let client = try await connection.client()
        try CLIInput.write(try await client.createDelegation(study, input: input))
    }
}


extension Components.Schemas.StudyDelegationPreset: ExpressibleByArgument {}
