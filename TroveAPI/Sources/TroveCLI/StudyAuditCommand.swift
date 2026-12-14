//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import ArgumentParser
import Foundation


struct GetStudyAudit: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "audit", abstract: "Read one authorized page of study audit events.")
    @OptionGroup var connection: ConnectionOptions
    @Argument(transform: CLIInput.uuid) var study: UUID
    @Option(help: "Maximum audit events on this page, from 1 to 100.") var limit = 50
    @Option(help: "The previous page's nextBefore for the same study.", transform: CLIInput.uuid) var before: UUID?

    func validate() throws {
        guard (1...100).contains(limit) else {
            throw ValidationError("Events per page must be between 1 and 100.")
        }
    }

    mutating func run() async throws {
        let client = try await connection.client()
        try CLIInput.write(try await client.getStudyAudit(study, limit: limit, before: before))
    }
}
