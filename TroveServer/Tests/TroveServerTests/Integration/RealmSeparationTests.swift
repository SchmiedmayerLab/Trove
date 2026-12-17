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


/// Researchers and participants sign in to separate realms, each with its own signing keys and clients.
struct RealmSeparationTests {
    enum Signer: Sendable {
        case researcherRealm
        case participantRealm

        var secret: String {
            switch self {
            case .researcherRealm: RealmSeparationTests.researcherSecret
            case .participantRealm: RealmSeparationTests.participantSecret
            }
        }

        var kid: String {
            switch self {
            case .researcherRealm: "researcher-key"
            case .participantRealm: "participant-key"
            }
        }
    }

    private struct Claims: JWTPayload {
        var iss: String
        var aud = KeycloakAudience(value: [TestApp.apiAudience])
        var sub = "realm-test-user"
        var exp = Date().addingTimeInterval(3600).timeIntervalSince1970
        var email = "test@example.com"
        var roles = [TestApp.researcherRole, TestApp.participantRole, "trove-platform-admin"]
        var groups = ["/Test Group/admin"]
        var azp: String
        var sid = UUID().uuidString

        func verify(using algorithm: some JWTAlgorithm) async throws {}
    }

    private static let researcherSecret = String(repeating: "researcher-realm-key-", count: 4)
    private static let participantSecret = String(repeating: "participant-realm-key-", count: 4)

    private static func keys(_ signer: Signer) async -> JWTKeyCollection {
        let keys = JWTKeyCollection()
        await keys.add(hmac: HMACKey(from: signer.secret), digestAlgorithm: .sha256, kid: .init(string: signer.kid))
        return keys
    }

    /// The authority that the middleware grants to a token, or the error it throws.
    private func context(
        issuer: String,
        client: String,
        signer: Signer,
        policy: KeycloakClientPolicy = .production,
        delegation: UUID? = nil,
        operationID: String = "protected"
    ) async throws -> AuthContext {
        let token = try await Self.keys(signer).sign(Claims(iss: issuer, azp: client), kid: .init(string: signer.kid))
        var headers: HTTPFields = [.authorization: "Bearer \(token)"]
        if let delegation, let name = HTTPField.Name("Trove-Delegation-ID") {
            headers[name] = delegation.uuidString
        }
        let middleware = AuthMiddleware(
            researcherKeys: FixedTokenKeys(collection: await Self.keys(.researcherRealm), identifiers: [Signer.researcherRealm.kid]),
            participantKeys: FixedTokenKeys(collection: await Self.keys(.participantRealm), identifiers: [Signer.participantRealm.kid]),
            tokenPolicy: try TestApp.tokenPolicy(algorithm: "HS256"),
            researcherRole: TestApp.researcherRole,
            participantRole: TestApp.participantRole,
            logger: .init(label: "RealmSeparationTests"),
            auditConfiguration: try .init(applicationRevision: nil),
            clientPolicy: policy
        )
        var captured: AuthContext?
        _ = try await middleware.intercept(
            .init(method: .get, scheme: "https", authority: "api.example.test", path: "/protected", headerFields: headers),
            body: nil,
            metadata: .init(),
            operationID: operationID
        ) { _, _, _ in
            captured = AuthContext.current
            return (.init(status: .noContent), nil)
        }
        return try #require(captured)
    }

    @Test(arguments: ["trove-web", "trove-cli"])
    func researcherRealmTokensHoldResearcherAuthorityWithoutTheParticipantRole(client: String) async throws {
        let context = try await context(issuer: TestApp.researcherIssuer, client: client, signer: .researcherRealm)
        #expect(Set(context.roles) == [TestApp.researcherRole, "trove-platform-admin"])
        #expect(context.groupMemberships == ["Test Group": .admin])
        #expect(context.issuer == TestApp.researcherIssuer)
        #expect {
            try AuthContext.$current.withValue(context) { try AuthContext.checkIsParticipant() }
        } throws: { ($0 as? ServerError)?.status == .forbidden }
    }

    @Test
    func participantRealmTokensHoldOnlyTheParticipantRole() async throws {
        let context = try await context(issuer: TestApp.participantIssuer, client: "trove-app", signer: .participantRealm)
        #expect(context.roles == [TestApp.participantRole])
        #expect(context.groupMemberships.isEmpty)
        #expect(context.issuer == TestApp.participantIssuer)
        #expect {
            try AuthContext.$current.withValue(context) { try AuthContext.checkIsResearcher() }
        } throws: { ($0 as? ServerError)?.status == .forbidden }
        try AuthContext.$current.withValue(context) { try AuthContext.checkIsParticipant() }
    }

    @Test(arguments: [
        (TestApp.participantIssuer, "trove-web"), (TestApp.participantIssuer, "trove-cli"),
        (TestApp.participantIssuer, "trove-draft-editor"), (TestApp.researcherIssuer, "trove-app")
    ])
    func aClientOfOneRealmIsRefusedFromTheOther(issuer: String, client: String) async throws {
        let signer: Signer = issuer == TestApp.researcherIssuer ? .researcherRealm : .participantRealm
        await #expect {
            try await context(issuer: issuer, client: client, signer: signer, delegation: client == "trove-draft-editor" ? UUID() : nil)
        } throws: { ($0 as? ServerError)?.status == .unauthorized }
    }

    @Test(arguments: [
        (TestApp.researcherIssuer, "trove-web", Signer.participantRealm),
        (TestApp.participantIssuer, "trove-app", Signer.researcherRealm),
        ("https://identity.example.test/realms/other", "trove-web", Signer.researcherRealm)
    ])
    func aTokenVerifiesOnlyWithTheKeysOfTheRealmThatItNames(issuer: String, client: String, signer: Signer) async throws {
        await #expect {
            try await context(issuer: issuer, client: client, signer: signer)
        } throws: { ($0 as? ServerError)?.status == .unauthorized }
    }

    @Test
    func delegatedDraftEditorTokensComeFromTheResearcherRealm() async throws {
        let delegation = UUID()
        let context = try await context(
            issuer: TestApp.researcherIssuer,
            client: "trove-draft-editor",
            signer: .researcherRealm,
            delegation: delegation,
            operationID: Operations.GetStudiesStudyId.id
        )
        #expect(context.clientAccess == .delegatedDraft)
        #expect(context.delegationID == delegation)
        #expect(context.roles.contains(TestApp.researcherRole))
    }

    @Test
    func theDevelopmentClientSignsInToBothRealmsOnlyInDevelopment() async throws {
        let development = KeycloakClientPolicy.configured(development: true)
        let researcher = try await context(
            issuer: TestApp.researcherIssuer, client: "trove-dev-cli", signer: .researcherRealm, policy: development
        )
        #expect(researcher.roles.contains(TestApp.researcherRole))
        let participant = try await context(
            issuer: TestApp.participantIssuer, client: "trove-dev-cli", signer: .participantRealm, policy: development
        )
        #expect(participant.roles == [TestApp.participantRole])
        for (issuer, signer) in [(TestApp.researcherIssuer, Signer.researcherRealm), (TestApp.participantIssuer, .participantRealm)] {
            await #expect {
                try await context(issuer: issuer, client: "trove-dev-cli", signer: signer)
            } throws: { ($0 as? ServerError)?.status == .unauthorized }
        }
    }

    @Test
    func platformInferenceRefusesAParticipantRealmToken() async throws {
        let participant = try await context(issuer: TestApp.participantIssuer, client: "trove-app", signer: .participantRealm)
        // The live role lookup is never reached: the gate checks the token's roles and client first.
        let authorization = AuthorizationService(platformAuthority: .init { _ in
            Issue.record("A participant realm token must not reach the live role lookup")
            throw ServerError.forbidden
        })
        await #expect {
            try await authorization.preparePlatformInference(role: "trove-platform-admin", context: participant)
        } throws: { ($0 as? ServerError)?.status == .forbidden }
    }
}
