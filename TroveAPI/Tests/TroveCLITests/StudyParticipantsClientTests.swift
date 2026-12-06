//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import Testing
import TroveAPIClient
@testable import TroveCLI


struct StudyParticipantsClientTests {
    @Test
    func readsOneScopedPage() async throws {
        let study = UUID()
        let cursor = UUID()
        let page = Components.Schemas.StudyParticipantStatusPage(
            studyId: study.uuidString, computedAt: Date(timeIntervalSince1970: 1_800_000_000), items: []
        )
        let transport = try AuthoringTransport(response: page, headers: [.contentType: "application/json", .cacheControl: "no-store"])
        let client = try AuthoringClient(serverURL: #require(URL(string: "https://research.example/api/v0")), token: "", transport: transport)
        #expect(try await client.getStudyParticipantStatus(study, after: cursor, limit: 25) == page)
        let records = await transport.records
        try #require(records.count == 1)
        let url = try #require(records[0].request.path.flatMap { URLComponents(string: $0) })
        #expect(url.path == "/studies/\(study.uuidString)/participants")
        #expect(url.queryItems?.contains(.init(name: "after", value: cursor.uuidString)) == true)
        #expect(url.queryItems?.contains(.init(name: "limit", value: "25")) == true)
        await #expect(throws: CLIError.invalidInput) { try await client.getStudyParticipantStatus(study, after: nil, limit: 26) }
        await #expect(throws: CLIError.requestFailed) { try await client.getStudyParticipantStatus(UUID(), after: nil, limit: 25) }
        #expect(await transport.records.count == 2)
    }

    @Test
    func parsesStudyParticipantsCommandWithUUIDCursor() throws {
        let study = UUID()
        let cursor = UUID()
        let options = ["--server", "https://research.example/api/v0", "--token-stdin", "--limit", "25", "--after"]
        let command = try #require(TroveCommand.parseAsRoot(["study", "participants", study.uuidString] + options + [cursor.uuidString])
            as? GetStudyParticipants)
        #expect(command.study == study)
        #expect(command.after == cursor)
        #expect(command.limit == 25)
        #expect(throws: (any Error).self) {
            try TroveCommand.parseAsRoot(["study", "participants", study.uuidString] + options + ["other-study"])
        }
    }
}
