// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


struct HostedAuthoringHTTPTests {
    /// What the dashboard and the command line call to set up research assistance and to generate a questionnaire.
    private static func assistanceRequests(group: UUID) -> [AuthRouteRequest] {
        let team = "\(apiBasePath)/groups/\(group)"
        let credential = Components.Schemas.InferenceConnectionCreateInput(
            routeId: "unconfigured", label: "Study authoring", credential: "synthetic", requestedPurpose: .questionnaireAuthoring
        )
        let connection = Components.Schemas.InferenceConnectionFirstUseInput(
            routeId: "unconfigured", label: "Study authoring", routeGeneration: "1", evidenceSHA256: String(repeating: "0", count: 64)
        )
        let candidate = Components.Schemas.HostedAuthoringCandidateInput(
            requestId: UUID().uuidString, connectionId: UUID().uuidString, componentId: UUID().uuidString
        )
        let job = "\(apiBasePath)/studies/\(UUID())/authoring-jobs/\(UUID())"
        return [
            .init(.GET, "\(team)/inference-routes"),
            .init(.POST, "\(team)/inference-connections", body: credential, idempotencyKey: UUID()),
            .init(.PUT, "\(team)/inference-connections/\(UUID())", body: connection),
            .init(.POST, "\(job)/hosted-candidate", body: candidate, ifMatch: UUID())
        ]
    }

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

    /// The runtime that production builds from an environment without an inference configuration, as a deployment
    /// with research assistance disabled has it.
    @Test
    func aDeploymentWithoutInferenceConfigurationOffersNoAuthoringTool() async throws {
        try await TestApp.withApp(
            token: .none,
            grantorAuthority: TeamFixtures.liveAccounts,
            platformAdministration: TeamFixtures.platform,
            inferenceConnections: { app in
                let configured = try await InferenceServingConfiguration.configured(application: app, environment: [:])
                return try #require(configured)
            }
        ) { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db).requireId()
            let administrator = try await TeamFixtures.token("team-administrator", groups: ["/Test Group/admin"])
            let platform = try await TeamFixtures.platformToken()

            let inventory = try await app.sendRequest(.GET, "\(apiBasePath)/platform/inference/routes") { $0.bearerAuth(platform) }
            try #require(inventory.status == .ok)
            let configured = try JSONDecoder().decode(Components.Schemas.PlatformInferenceRoutes.self, from: Data(buffer: inventory.body))
            #expect(configured.routes.isEmpty && configured.defaultSettings.selection == nil)

            for request in Self.assistanceRequests(group: group) {
                try await request.expectStatus(.serviceUnavailable, on: app, token: administrator)
            }

            let sql = try #require(app.db as? any SQLDatabase)
            for table in ["inference_connections", "inference_credential_commands", "hosted_authoring_attempts"] {
                let rows = try await sql.raw("SELECT 1 AS present FROM \(ident: table)").all()
                #expect(rows.isEmpty, "\(table) has rows")
            }
        }
    }
}
