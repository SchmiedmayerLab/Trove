//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import HTTPTypes
import Testing
import TroveAPIClient
@testable import TroveCLI


struct DelegationClientTests {
    private let study = UUID()
    private let grantID = UUID()

    private func grant(study: UUID? = nil, revokedAt: Date? = nil) -> Components.Schemas.StudyDelegation {
        .init(
            id: grantID.uuidString,
            studyId: (study ?? self.study).uuidString,
            clientId: "trove-draft-editor",
            preset: .editStudyDraft,
            operations: [.inspect, .edit, .validate],
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            expiresAt: Date(timeIntervalSince1970: 1_800_003_600),
            revokedAt: revokedAt
        )
    }

    private func client(_ transport: AuthoringTransport) throws -> AuthoringClient {
        AuthoringClient(serverURL: try #require(URL(string: "https://research.example/api/v0")), token: "synthetic-test-credential", transport: transport)
    }

    @Test
    func createSendsTheTypedGrantRequest() async throws {
        let transport = try AuthoringTransport(response: grant(), status: 201)
        let input = Components.Schemas.StudyDelegationInput(
            clientId: "trove-draft-editor", preset: .editStudyDraft, expiresAt: Date(timeIntervalSince1970: 1_800_003_600)
        )
        let result = try await client(transport).createDelegation(study, input: input)
        #expect(result == grant())
        let record = try #require(await transport.records.first)
        #expect(record.request.method == .post)
        #expect(record.request.path == "/studies/\(study.uuidString)/delegations")
        #expect(record.request.headerFields[.authorization] == "Bearer synthetic-test-credential")
        #expect(record.request.headerFields[.ifMatch] == nil)
        let body = try JSONSerialization.jsonObject(with: record.body) as? [String: String]
        #expect(body?["clientId"] == "trove-draft-editor")
        #expect(body?["preset"] == "editStudyDraft")
        #expect(body?.keys.sorted() == ["clientId", "expiresAt", "preset"])
    }

    @Test
    func createRejectsAGrantForAnotherStudyOrAlreadyRevoked() async throws {
        let input = Components.Schemas.StudyDelegationInput(clientId: "trove-draft-editor", preset: .editStudyDraft, expiresAt: Date())
        for response in [grant(study: UUID()), grant(revokedAt: Date())] {
            let transport = try AuthoringTransport(response: response, status: 201)
            await #expect(throws: CLIError.requestFailed) {
                _ = try await client(transport).createDelegation(study, input: input)
            }
        }
    }

    @Test
    func listPagesWithBoundedLimitAndCursor() async throws {
        let before = UUID()
        let page = Components.Schemas.StudyDelegationPage(items: [grant()], nextBefore: grantID.uuidString)
        let transport = try AuthoringTransport(response: page)
        #expect(try await client(transport).listDelegations(study, limit: 1, before: before) == page)
        let record = try #require(await transport.records.first)
        #expect(record.request.method == .get)
        let path = try #require(record.request.path)
        let components = try #require(URLComponents(string: path))
        #expect(components.path == "/studies/\(study.uuidString)/delegations")
        #expect(Set(components.queryItems ?? []) == [.init(name: "limit", value: "1"), .init(name: "before", value: before.uuidString)])
        for limit in [0, 101] {
            await #expect(throws: CLIError.invalidInput) {
                _ = try await client(transport).listDelegations(study, limit: limit, before: nil)
            }
        }
        let foreign = try AuthoringTransport(response: Components.Schemas.StudyDelegationPage(items: [grant(study: UUID())]))
        await #expect(throws: CLIError.requestFailed) {
            _ = try await client(foreign).listDelegations(study, limit: 10, before: nil)
        }
        let oversized = try AuthoringTransport(response: Components.Schemas.StudyDelegationPage(items: [grant(), grant()]))
        await #expect(throws: CLIError.requestFailed) {
            _ = try await client(oversized).listDelegations(study, limit: 1, before: nil)
        }
    }

    @Test
    func revokeRequiresTheRevokedGrant() async throws {
        let revoked = grant(revokedAt: Date(timeIntervalSince1970: 1_800_000_100))
        let transport = try AuthoringTransport(response: revoked)
        #expect(try await client(transport).revokeDelegation(study, delegation: grantID) == revoked)
        let record = try #require(await transport.records.first)
        #expect(record.request.method == .post)
        #expect(record.request.path == "/studies/\(study.uuidString)/delegations/\(grantID.uuidString)/revoke")
        let active = try AuthoringTransport(response: grant())
        await #expect(throws: CLIError.requestFailed) {
            _ = try await client(active).revokeDelegation(study, delegation: grantID)
        }
        let denied = try AuthoringTransport(response: revoked, status: 403)
        await #expect(throws: CLIError.httpStatus(403)) {
            _ = try await client(denied).revokeDelegation(study, delegation: grantID)
        }
    }

    @Test
    func commandsValidateTheirBoundsAndPresets() throws {
        let common = ["--server", "https://research.example/api/v0", "--token-stdin", "--study", study.uuidString]
        let create = ["delegation", "create"] + common + ["--client", "trove-draft-editor", "--preset", "inspectStudy"]
        #expect(try TroveCommand.parseAsRoot(create + ["--expires-in-minutes", "60"]) is CreateDelegation)
        for value in ["0", "1441"] {
            #expect(throws: (any Error).self) { try TroveCommand.parseAsRoot(create + ["--expires-in-minutes", value]) }
        }
        let unknownPreset = ["delegation", "create"] + common + ["--client", "c", "--preset", "publishStudy", "--expires-in-minutes", "5"]
        #expect(throws: (any Error).self) { try TroveCommand.parseAsRoot(unknownPreset) }
        #expect(try TroveCommand.parseAsRoot(["delegation", "list"] + common) is ListDelegations)
        #expect(throws: (any Error).self) { try TroveCommand.parseAsRoot(["delegation", "list"] + common + ["--limit", "101"]) }
        #expect(try TroveCommand.parseAsRoot(["delegation", "revoke", grantID.uuidString] + common) is RevokeDelegation)
        // Delegations are managed with interactive authority only.
        #expect(throws: (any Error).self) {
            try TroveCommand.parseAsRoot(["delegation", "revoke", grantID.uuidString] + common + ["--delegation", UUID().uuidString])
        }
    }
}
