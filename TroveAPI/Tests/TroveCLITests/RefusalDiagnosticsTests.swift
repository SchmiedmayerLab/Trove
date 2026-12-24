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


struct RefusalDiagnosticsTests {
    @Test
    func refusedPublicationKeepsOnlyTheTypedFindings() async throws {
        let finding = Components.Schemas.ValidationDiagnostic(
            severity: .error,
            source: .trove,
            rule: "collection-route-unavailable",
            path: "collectionRequirements[0]",
            message: "The collection route is unavailable."
        )
        let transport = try AuthoringTransport(
            response: Components.Schemas.ProblemDetails(
                title: "Conflict", status: 409, detail: "Sensitive upstream content must not be printed", diagnostics: [finding]
            ),
            status: 409,
            headers: [.contentType: "application/problem+json"]
        )
        let client = AuthoringClient(
            serverURL: try #require(URL(string: "https://research.example/api/v0")), token: "synthetic", transport: transport
        )
        await #expect(throws: CLIError.refused(409, [finding])) {
            try await client.publishStudy(UUID(), revision: UUID(), validation: UUID())
        }
        let pipe = Pipe()
        let exit = CLIEntryPoint.writeHTTPFailure(409, hostedRecovery: nil, diagnostics: [finding], to: pipe.fileHandleForWriting)
        try pipe.fileHandleForWriting.close()
        let written = try #require(try pipe.fileHandleForReading.readToEnd())
        let document = try #require(JSONSerialization.jsonObject(with: written) as? [String: [String: Any]])
        let diagnostics = try #require(document["error"]?["diagnostics"] as? [[String: Any]])
        #expect(exit == 12)
        #expect(diagnostics.map { $0["rule"] as? String } == ["collection-route-unavailable"])
        #expect(!String(decoding: written, as: UTF8.self).contains("Sensitive"))
    }
}
