//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import TroveAPIServer
@testable import TroveServer
import Vapor


extension InferenceConnectionFirstUseHTTPTests {
    static func firstUseRequest(_ id: UUID, input: Input? = nil) -> AuthRouteRequest {
        .init(.PUT, "\(collection)/\(id)", body: input)
    }

    static func authRequests() -> [AuthRouteRequest] {
        teamRouteRequests(dummyUUID, input: nil).map(\.request) + [firstUseRequest(dummyUUID)]
    }

    private static func teamRouteRequests(
        _ connectionID: UUID, input: Input?
    ) -> [(request: AuthRouteRequest, permission: InferenceConnectionAccess.Permission)] {
        let connection = "\(collection)/\(connectionID)"
        let creation = Components.Schemas.InferenceConnectionCreateInput(
            routeId: "registered",
            defaultGrant: input?.defaultGrant,
            label: "Authorization fixture",
            credential: "synthetic-fixture",
            requestedPurpose: .questionnaireAuthoring
        )
        let approval = Components.Schemas.InferencePolicyApprovalInput(
            routeGeneration: "1",
            routeRevision: "approved-revision",
            evidenceSHA256: evidence,
            validUntil: Date().addingTimeInterval(300),
            allowedPrincipals: [.init(issuer: TestApp.researcherIssuer, subject: "researcher-test-user")]
        )
        let rotation = AuthRouteRequest(
            .POST,
            "\(connection)/rotate-credential",
            body: Components.Schemas.InferenceCredentialRotationInput(credential: "synthetic-fixture"),
            idempotencyKey: UUID()
        )
        return [
            (.init(.GET, "\(groupPath)/inference-routes"), .manageCredentials),
            (.init(.POST, collection, body: creation, idempotencyKey: UUID()), .manageCredentials),
            (.init(.GET, connection), .readMetadata),
            (rotation, .manageCredentials),
            (.init(.POST, "\(connection)/disable"), .manageCredentials),
            (.init(.POST, "\(connection)/policy-approvals", body: approval), .approvePolicy),
            (.init(.POST, "\(connection)/policy-approvals/\(dummyUUID)/revoke"), .approvePolicy),
            (.init(.POST, "\(connection)/check"), .checkConnection)
        ]
    }

    static func verifyTeamRouteAuthorization(on app: Application, connectionID: UUID, input: Input) async throws {
        let outsider = try await token(subject: "outsider", groups: ["/Other/admin", "/Other/principal-investigator"])
        let researcher = try await token(subject: "reader", groups: ["/Inference/researcher"])
        let admin = try await token(subject: "admin-without-investigator", groups: ["/Inference/admin"])
        for (request, permission) in teamRouteRequests(connectionID, input: input) {
            try await request.expectStatus(.unauthorized, on: app, token: nil)
            try await request.expectStatus(.forbidden, on: app, token: outsider)
            try await request.expectStatus(permission == .readMetadata ? .ok : .forbidden, on: app, token: researcher)
            if permission == .approvePolicy {
                try await request.expectStatus(.forbidden, on: app, token: admin)
            }
        }
    }
}
