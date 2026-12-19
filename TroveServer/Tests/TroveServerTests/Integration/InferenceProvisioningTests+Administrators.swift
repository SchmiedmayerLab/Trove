// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


/// Decisions of a platform administrator, made with the administrator's own authority, outlast later generations of the
/// deployment's route.
extension InferenceProvisioningTests {
    struct Administrator {
        let service: InferenceConnectionService
        let access: PlatformAdministrationAccess
    }

    static func administrator(of provisioning: InferenceProvisioning) async throws -> Administrator {
        let authorization = AuthorizationService(platformAuthority: TeamFixtures.liveAccounts, platformAdminRole: TeamFixtures.platformAdminRole)
        let context = AuthContext(
            issuer: TestApp.researcherIssuer,
            subject: TeamFixtures.platformAdministrator,
            email: "admin@example.com",
            roles: [TeamFixtures.platformAdminRole],
            realm: .researcher,
            participantRole: TestApp.participantRole,
            executingClientID: "trove-web",
            tokenExpiresAt: Date().addingTimeInterval(3600)
        )
        let service = InferenceConnectionService(
            database: provisioning.service.database, authorization: authorization, routes: provisioning.service.routes
        )
        let access = try await authorization.preparePlatformAdministration(role: TeamFixtures.platformAdminRole, context: context)
        return .init(service: service, access: access)
    }

    static func generationOne(_ provisioning: InferenceProvisioning) throws -> InferenceConnectionService.ReviewedCredentialRoute {
        .init(id: "gateway", generation: 1, evidenceSHA256: try #require(provisioning.routes.first).evidenceSHA256)
    }

    static func activeVersion(on app: Application, credential: UUID) async throws -> UUID {
        let ids = try await strings("id", on: app, """
            SELECT id FROM integration_credential_versions WHERE credential_id = \(bind: credential) AND state = 'active'
            """)
        let first = try #require(ids.first)
        return try #require(UUID(uuidString: first))
    }

    static func auditActors(of action: String, on app: Application) async throws -> [String] {
        try await strings("actor_subject", on: app, "SELECT actor_subject FROM audit_events WHERE action = \(bind: action) ORDER BY actor_subject")
    }

    static func grantedTeams(on app: Application) async throws -> [String] {
        let current = try await InferencePlatformDefault.read(on: try #require(app.db as? any SQLDatabase))
        return try await strings("group_id", on: app, """
            SELECT group_id FROM inference_platform_default_eligibility WHERE default_revision = \(bind: current.revision) AND eligible
            """)
            .map { $0.lowercased() }
    }

    @Test
    func aNewGenerationCarriesTheKeyThatAnAdministratorRotated() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            let first = try Self.provisioning(Self.routeJSON(teams: [Self.lab]), provider: provider, on: app)
            _ = try await first.run()
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            let administrator = try await Self.administrator(of: first)
            let rotation = InferenceConnectionService.PlatformCredentialRotationRequest(
                route: try Self.generationOne(first),
                credentialID: credential,
                versionID: UUID(),
                expectedVersionID: try await Self.activeVersion(on: app, credential: credential)
            )
            _ = try await administrator.service.rotatePlatformCredential(
                rotation, credential: Data("synthetic-rotated-key".utf8), access: administrator.access
            )
            let report = try await Self.provisioning(Self.routeJSON(teams: [Self.lab], generation: 2), provider: provider, on: app).run()
            #expect(report.credentials == [.carried])
            #expect(report.defaultSelected)
            // The source is not read again; the vault reads the administrator's version, the second write.
            #expect(provider.reads.withLock { $0 } == 1)
            #expect(provider.vaultReads.withLock { $0 } == [2])
            let next = InferenceProvisioning.credentialID(routeID: "gateway", generation: 2)
            _ = try await Self.activeVersion(on: app, credential: next)
            #expect(try await Self.auditActors(of: "integration.platform.credential.activated", on: app) == [
                "inference-provisioning", "inference-provisioning", TeamFixtures.platformAdministrator
            ].sorted())
        }
    }

    @Test
    func aCredentialThatAnAdministratorRevokedIsNotReplacedInTheNextGeneration() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            let first = try Self.provisioning(Self.routeJSON(teams: [Self.lab]), provider: provider, on: app)
            _ = try await first.run()
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            let administrator = try await Self.administrator(of: first)
            try await administrator.service.changePlatformCredential(
                .revoke(id: credential, expected: .init(active: try await Self.activeVersion(on: app, credential: credential), pending: nil)),
                route: try Self.generationOne(first),
                access: administrator.access
            )
            let report = try await Self.provisioning(Self.routeJSON(teams: [Self.lab], generation: 2), provider: provider, on: app).run()
            #expect(report == .init(registrations: [.advanced], credentials: [.previousRevoked]))
            #expect(provider.reads.withLock { $0 } == 1)
            let next = InferenceProvisioning.credentialID(routeID: "gateway", generation: 2)
            #expect(try await Self.strings("id", on: app, "SELECT id FROM integration_credentials WHERE id = \(bind: next)").isEmpty)
            #expect(try await InferencePlatformDefault.read(on: try #require(app.db as? any SQLDatabase)).routeGeneration == 1)
        }
    }

    @Test
    func revokedAssignmentsAndDefaultGrantsStayRevokedInLaterGenerations() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            let first = try Self.provisioning(Self.routeJSON(teams: [Self.lab, Self.sleep]), provider: provider, on: app)
            _ = try await first.run()
            let administrator = try await Self.administrator(of: first)
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            let assignment = IntegrationCredentialRepository.Assignment(
                id: InferenceProvisioning.assignmentID(credentialID: credential, groupID: Self.lab), credentialID: credential, groupID: Self.lab
            )
            try await administrator.service.changePlatformCredential(
                .revokeAssignment(assignment), route: try Self.generationOne(first), access: administrator.access
            )
            let selection = try await InferencePlatformDefault.read(on: try #require(app.db as? any SQLDatabase))
            _ = try await administrator.service.setPlatformDefaultEligibility(
                .init(groupID: Self.sleep, defaultRevision: selection.revision, expectedSequence: 1, eligible: false),
                access: administrator.access
            )
            let next = Self.routeJSON(teams: [Self.lab, Self.sleep], generation: 2)
            let report = try await Self.provisioning(next, provider: provider, on: app).run()
            #expect(report.credentials == [.carried])
            #expect(report.assignments == 1)
            #expect(report.defaultSelected)
            #expect(report.eligibilityGrants == 1)
            let secondCredential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 2)
            let assigned = try await Self.strings("group_id", on: app, """
                SELECT group_id FROM integration_credential_assignments WHERE credential_id = \(bind: secondCredential)
                """)
            #expect(assigned.map { $0.lowercased() } == [Self.sleep.uuidString.lowercased()])
            #expect(try await Self.grantedTeams(on: app) == [Self.lab.uuidString.lowercased()])
            // A third generation keeps both decisions.
            let third = try await Self.provisioning(Self.routeJSON(teams: [Self.lab, Self.sleep], generation: 3), provider: provider, on: app).run()
            #expect(third.credentials == [.carried])
            #expect(third.assignments == 1)
            #expect(third.eligibilityGrants == 1)
        }
    }

    @Test
    func aRefusedWriteChangesNothingAndTheNextRunWritesAgain() async throws {
        try await Self.withApp { app in
            let provider = Provider()
            provider.refusals.withLock { $0 = ["InvalidRequestException"] }
            let route = Self.routeJSON(teams: [Self.lab])
            let first = try await Self.provisioning(route, provider: provider, on: app).run()
            #expect(first == .init(registrations: [.registered], credentials: [.refused("InvalidRequestException")]))
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            #expect(try await Self.strings("state", on: app, """
                SELECT state FROM integration_credential_versions WHERE credential_id = \(bind: credential)
                """) == ["aborted"])
            let second = try await Self.provisioning(route, provider: provider, on: app).run()
            #expect(second.credentials == [.imported])
            #expect(provider.reads.withLock { $0 } == 2)
        }
    }
}
