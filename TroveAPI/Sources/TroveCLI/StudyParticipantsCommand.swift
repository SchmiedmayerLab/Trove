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


struct GetStudyParticipants: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "participants", abstract: "Read a page of study participant status.")
    @OptionGroup var connection: ConnectionOptions
    @Argument(transform: CLIInput.uuid) var study: UUID
    @Option(help: "Maximum enrollments per page, from 1 to 25.") var limit = 10
    @Option(help: "Continuation from the previous page of this study.", transform: CLIInput.uuid) var after: UUID?

    mutating func run() async throws {
        try CLIInput.write(try await connection.client().getStudyParticipantStatus(study, after: after, limit: limit))
    }
}


extension AuthoringClient {
    func getStudyParticipantStatus(_ study: UUID, after: UUID?, limit: Int) async throws -> Components.Schemas.StudyParticipantStatusPage {
        guard (1...25).contains(limit) else { throw CLIError.invalidInput }
        return try await request(revision: nil) { client in
            let page = try await client.getStudyParticipantStatus(.init(
                path: .init(studyId: study.uuidString), query: .init(after: after?.uuidString, limit: limit)
            )).ok.body.json
            guard UUID(uuidString: page.studyId) == study, page.items.count <= limit else { throw CLIError.requestFailed }
            return page
        }
    }
}
