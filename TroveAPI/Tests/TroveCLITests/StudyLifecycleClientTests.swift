// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import TroveAPIClient
@testable import TroveCLI


struct StudyLifecycleClientTests {
    private static func state(_ study: UUID, version: Int64) -> Components.Schemas.StudyLifecycleState {
        .init(
            studyId: study.uuidString.lowercased(),
            version: version,
            stateTag: "\"study-\(study.uuidString.lowercased())-lifecycle-v\(version)\"",
            recruitment: .open,
            execution: version == 1 ? .active : .paused,
            archived: false
        )
    }

    /// The transition sends the reviewed state tag unchanged, the command key and the typed command.
    @Test
    func transitionSendsTheExactStateTagAndCommandKey() async throws {
        let study = UUID(), key = UUID()
        let tag = Self.state(study, version: 1).stateTag
        let receipt = Components.Schemas.StudyLifecycleTransitionReceipt(
            transition: .init(id: UUID().uuidString, version: 2, command: .pause, reason: "Site audit", occurredAt: Date(timeIntervalSince1970: 0)),
            state: Self.state(study, version: 2)
        )
        let transport = try AuthoringTransport(response: receipt, status: 201)
        let client = try AuthoringClient(serverURL: #require(URL(string: "https://research.example/api/v0")), token: "", transport: transport)
        let result = try await client.transitionStudyLifecycle(
            study, command: .pause, stateTag: tag, reason: "Site audit", policyReference: nil, commandID: key
        )
        #expect(result == receipt)
        let record = try #require(await transport.records.first)
        #expect(record.request.headerFields[.ifMatch] == tag)
        #expect(record.request.headerFields[try #require(.init("Idempotency-Key"))] == key.uuidString)
        let body = try JSONDecoder().decode(Components.Schemas.StudyLifecycleTransitionInput.self, from: record.body)
        #expect(body.command == .pause && body.reason == "Site audit" && body.policyReference == nil)
        await #expect(throws: CLIError.self) {
            try await client.transitionStudyLifecycle(
                UUID(), command: .pause, stateTag: tag, reason: "Site audit", policyReference: nil, commandID: key
            )
        }
        #expect(await transport.records.count == 1)
    }

    @Test
    func lifecycleReadRefusesAnotherStudy() async throws {
        let study = UUID()
        let history = Components.Schemas.StudyLifecycleHistory(state: Self.state(study, version: 1), transitions: [])
        let transport = try AuthoringTransport(response: history, headers: [.contentType: "application/json", .cacheControl: "no-store"])
        let client = try AuthoringClient(serverURL: #require(URL(string: "https://research.example/api/v0")), token: "", transport: transport)
        #expect(try await client.getStudyLifecycle(study, before: nil, limit: 10) == history)
        await #expect(throws: CLIError.self) { try await client.getStudyLifecycle(UUID(), before: nil, limit: 10) }
    }
}
