//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import HTTPTypes
import JWTKit
import Testing
import TroveAPIServer
@testable import TroveServer


struct IdentityProviderBindingTests {
    private struct Claims: JWTPayload {
        enum CodingKeys: String, CodingKey {
            case iss, aud, sub, exp, email, roles, groups, azp, sid
            case identityProvider = "identity_provider"
        }

        var iss = TestApp.issuer
        var aud = KeycloakAudience(value: [TestApp.apiAudience])
        var sub = "researcher-test-user"
        var exp = Date().addingTimeInterval(3600).timeIntervalSince1970
        var email = "test@example.com"
        var roles = [TestApp.researcherRole, TestApp.participantRole, "trove-platform-admin"]
        var groups = ["/Test Group/admin"]
        var azp = "trove-web"
        var sid = UUID().uuidString
        var identityProvider: String?

        func verify(using algorithm: some JWTAlgorithm) async throws {}
    }

    /// The authority that the middleware grants to a token of a session with the given identity provider.
    private func context(
        configured: String?, session: String?, client: String = "trove-web", delegation: UUID? = nil, operationID: String = "protected"
    ) async throws -> AuthContext {
        let keys = JWTKeyCollection()
        await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
        let token = try await keys.sign(Claims(azp: client, identityProvider: session), kid: "test-key")
        var headers: HTTPFields = [.authorization: "Bearer \(token)"]
        if let delegation, let name = HTTPField.Name("Trove-Delegation-ID") {
            headers[name] = delegation.uuidString
        }
        let middleware = AuthMiddleware(
            keyProvider: FixedTokenKeys(collection: keys, identifiers: ["test-key"]),
            tokenPolicy: try .init(issuer: TestApp.issuer, apiAudience: TestApp.apiAudience, algorithm: "HS256"),
            researcherRole: TestApp.researcherRole,
            participantRole: TestApp.participantRole,
            logger: .init(label: "IdentityProviderBindingTests"),
            auditConfiguration: try .init(applicationRevision: nil),
            clientPolicy: .configured(identityProvider: configured)
        )
        var captured: AuthContext?
        _ = try await middleware.intercept(
            .init(
                method: .get,
                scheme: "https",
                authority: "api.example.test",
                path: "/protected",
                headerFields: headers
            ),
            body: nil,
            metadata: .init(),
            operationID: operationID
        ) { _, _, _ in
            captured = AuthContext.current
            return (.init(status: .noContent), nil)
        }
        return try #require(captured)
    }

    @Test
    func sessionOfTheConfiguredProviderKeepsItsAuthority() async throws {
        let context = try await context(configured: "institution", session: "institution")
        #expect(Set(context.roles) == [TestApp.researcherRole, TestApp.participantRole, "trove-platform-admin"])
        #expect(context.groupMemberships == ["Test Group": .admin])
    }

    @Test(arguments: [nil, "other", "Institution", "institution "])
    func otherSessionsKeepOnlyTheParticipantRole(session: String?) async throws {
        let context = try await context(configured: "institution", session: session)
        #expect(context.roles == [TestApp.participantRole])
        #expect(context.groupMemberships.isEmpty)
        #expect {
            try AuthContext.$current.withValue(context) { try AuthContext.checkIsResearcher() }
        } throws: { ($0 as? ServerError)?.status == .forbidden }
        try AuthContext.$current.withValue(context) { try AuthContext.checkIsParticipant() }
    }

    @Test(arguments: [nil, "institution"])
    func withoutAConfiguredProviderEverySessionKeepsItsAuthority(session: String?) async throws {
        let context = try await context(configured: nil, session: session)
        #expect(Set(context.roles) == [TestApp.researcherRole, TestApp.participantRole, "trove-platform-admin"])
        #expect(context.groupMemberships == ["Test Group": .admin])
    }

    @Test(arguments: [nil, "institution"])
    func delegatedDraftEditorFollowsTheBinding(session: String?) async throws {
        let delegation = UUID()
        let context = try await context(
            configured: "institution",
            session: session,
            client: "trove-draft-editor",
            delegation: delegation,
            operationID: Operations.GetStudiesStudyId.id
        )
        #expect(context.clientAccess == .delegatedDraft)
        #expect(context.delegationID == delegation)
        if session == nil {
            #expect(context.roles == [TestApp.participantRole])
            #expect(context.groupMemberships.isEmpty)
        } else {
            #expect(context.roles.contains(TestApp.researcherRole))
            #expect(context.groupMemberships == ["Test Group": .admin])
        }
    }

    @Test
    func theEnvironmentConfiguresTheBinding() {
        let bound = KeycloakClientPolicy.configured(environment: ["KEYCLOAK_IDENTITY_PROVIDER": "institution"], development: false)
        #expect(bound.identityProvider == "institution")
        #expect(bound.isBound(sessionIdentityProvider: "institution"))
        #expect(!bound.isBound(sessionIdentityProvider: nil))
        let unbound = KeycloakClientPolicy.configured(environment: [:], development: false)
        #expect(unbound.identityProvider == nil)
        #expect(unbound.isBound(sessionIdentityProvider: nil))
    }

    @Test
    func platformInferenceRequiresABoundSession() async throws {
        let unbound = try await context(configured: "institution", session: nil)
        // The live role lookup is never reached: the gate checks the bound token first.
        let authorization = AuthorizationService(platformAuthority: .init { _ in
            Issue.record("An unbound session must not reach the live role lookup")
            throw ServerError.forbidden
        })
        await #expect {
            try await authorization.preparePlatformInference(role: "trove-platform-admin", context: unbound)
        } throws: { ($0 as? ServerError)?.status == .forbidden }
    }
}
