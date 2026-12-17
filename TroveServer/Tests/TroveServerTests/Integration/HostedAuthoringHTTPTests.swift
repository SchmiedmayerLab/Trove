// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


struct HostedAuthoringHTTPTests {
    @Test
    func hostedCandidateRequiresAuthenticationAndConfiguredRuntime() async throws {
        try await TestApp.withApp { app, token in
            let endpoint = "\(apiBasePath)/studies/\(UUID().uuidString)/authoring-jobs/\(UUID().uuidString)/hosted-candidate"
            let input = Components.Schemas.HostedAuthoringCandidateInput(
                requestId: UUID().uuidString, connectionId: UUID().uuidString, componentId: UUID().uuidString
            )
            let reviewedRevision = "\"\(UUID().uuidString)\""
            let unauthenticated = try await app.sendRequest(.POST, endpoint, beforeRequest: { request in
                request.headers.replaceOrAdd(name: "If-Match", value: reviewedRevision)
                try request.encodeJSONBody(input)
            })
            #expect(unauthenticated.status == .unauthorized)
            // An account without a team membership is refused before its body is read.
            let nonMember = try await app.sendRequest(.POST, endpoint, beforeRequest: { request in
                request.bearerAuth(token)
                request.headers.replaceOrAdd(name: "If-Match", value: reviewedRevision)
                try request.encodeJSONBody(["requestId": String(repeating: "X", count: 4096)])
            })
            #expect(nonMember.status == .forbidden)
            try await GroupFixtures.createGroup(on: app.db)
            try await TeamFixtures.grant(["/Test Group/researcher"], on: app.db)
            let unconfigured = try await app.sendRequest(.POST, endpoint, beforeRequest: { request in
                request.bearerAuth(token)
                request.headers.replaceOrAdd(name: "If-Match", value: reviewedRevision)
                try request.encodeJSONBody(input)
            })
            #expect(unconfigured.status == .serviceUnavailable)
            let oversized = try await app.sendRequest(.POST, endpoint, beforeRequest: { request in
                request.bearerAuth(token)
                request.headers.replaceOrAdd(name: "If-Match", value: reviewedRevision)
                try request.encodeJSONBody(["requestId": String(repeating: "X", count: 4096)])
            })
            #expect(oversized.status.code == 413)
        }
    }
}
