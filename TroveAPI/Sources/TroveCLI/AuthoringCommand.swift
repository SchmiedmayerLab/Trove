// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import ArgumentParser
import Foundation


struct JobCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "job", subcommands: [GetJob.self, CancelJob.self])
}

struct JobOptions: ParsableArguments {
    @OptionGroup var connection: ConnectionOptions
    @OptionGroup var draft: DraftAccessOptions
    @Option(transform: CLIInput.uuid) var study: UUID
    @Argument(transform: CLIInput.uuid) var job: UUID
}

struct GetJob: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "get", abstract: "Read the authorized job state and available source passages.")
    @OptionGroup var options: JobOptions

    func run() async throws {
        let client = try await options.connection.client(delegated: options.draft.delegation != nil)
        try CLIInput.write(try await client.getJob(study: options.study, job: options.job, delegation: options.draft.delegation))
    }
}

struct CancelJob: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "cancel", abstract: "Cancel the server job and discard retained source content.")
    @OptionGroup var options: JobOptions

    func run() async throws {
        let client = try await options.connection.client(delegated: options.draft.delegation != nil)
        try CLIInput.write(try await client.cancelJob(study: options.study, job: options.job, delegation: options.draft.delegation))
    }
}

struct ExtractJob: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "extract", abstract: "Extract passages from the reviewed source document.")
    @OptionGroup var options: JobOptions

    func run() async throws {
        let client = try await options.connection.client(delegated: options.draft.delegation != nil)
        try CLIInput.write(try await client.extractJob(study: options.study, job: options.job, delegation: options.draft.delegation))
    }
}

struct AuthoringCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "authoring",
        subcommands: [CreateJob.self, ExtractJob.self, GetJob.self, SubmitCandidate.self, HostedCandidate.self, ApplyCandidate.self, CancelJob.self]
    )
}
