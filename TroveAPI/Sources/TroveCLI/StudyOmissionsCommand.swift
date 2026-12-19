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


struct GetStudyOmissions: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "omissions",
        abstract: "Read the source records omitted from a study's data, with counts by stream and reason.",
        discussion: "Requires a data grant on the study: data-reader, data-exporter or principal-investigator. "
            + "An omission names a source record, its stream, "
            + "its measured interval and the registered reasons, never its clinical content. Entries are listed newest first."
    )
    @OptionGroup var connection: ConnectionOptions
    @Argument(transform: CLIInput.uuid) var study: UUID
    @Option(help: "Maximum entries, from 1 to 100.") var limit: Int = 50
    @Option(help: "Opaque nextBefore from a previous page of this study.", transform: CLIInput.uuid) var before: UUID?

    func validate() throws {
        guard (1...100).contains(limit) else {
            throw ValidationError("Entries per page must be between 1 and 100.")
        }
    }

    mutating func run() async throws {
        let client = try await connection.client()
        try CLIInput.write(try await client.getStudyOmissions(study, limit: limit, before: before))
    }
}
