//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import JWTKit
import SQLKit
import Synchronization
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


struct InferencePlatformDefaultEligibilityTests {
    private static let platformPath = "\(apiBasePath)/platform/inference"
    private static let role = "platform-inference-fixture"
    private static let digest = String(repeating: "d", count: 64)
    private static let routeID = "default-eligibility-fixture"

    private static func fixture(
        on database: any Database,
        registerRouteOn operatorSQL: (any SQLDatabase)? = nil,
        hasLiveRole: @escaping @Sendable () -> Bool = { true }
    ) async throws -> (InferenceConnectionService, PlatformAdministrationAccess) {
        let sql = try #require(operatorSQL ?? (database as? any SQLDatabase))
        try await sql.raw("""
            INSERT INTO inference_route_registrations (id, route_id, generation, route_revision, evidence_sha256, upstream_allowance_id)
            VALUES (\(bind: UUID()), \(bind: Self.routeID), 1, 'reviewed', \(bind: Self.digest), 'synthetic-allowance')
            """)
            .run()
        let (authorization, access) = try await Self.platformAccess(hasLiveRole: hasLiveRole)
        let route = InferenceConnectionService.Route(
            generation: 1,
            revision: "reviewed",
            evidenceSHA256: Self.digest,
            model: "fixture-model",
            credentialStore: { _, _ in throw InferenceConnectionService.Failure.unavailable }
        )
        return (.init(database: database, authorization: authorization, routes: [Data(Self.routeID.utf8): route]), access)
    }

    private static func selectDefault(
        previous: UUID, service: InferenceConnectionService, access: PlatformAdministrationAccess
    ) async throws -> UUID {
        try await service.setPlatformDefault(.init(
            expectedRevision: previous, routeID: Self.routeID, generation: 1, evidenceSHA256: Self.digest
        ), access: access).revision
    }

    private static func expectHostedDenial(
        _ service: InferenceConnectionService, actor: AuditEvent.Context, team: UUID, connection: UUID
    ) async {
        await #expect(throws: InferenceConnectionService.Failure.unavailable) {
            try await service.database.transaction { transaction in
                try await service.approvedCredential(groupID: team, connectionID: connection, on: transaction) { _, refresh in
                    #expect(refresh)
                    return actor
                }
            }
        }
    }

    private static func operatorToken() async throws -> String {
        let keys = JWTKeyCollection()
        await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
        return try await TestApp.signToken(keys: keys, subject: "platform-operator", roles: [Self.role], groups: [])
    }

    private static func revokeDirectly(
        team: UUID, revision: UUID, actor: AuditEvent.Context, on database: any Database
    ) async throws {
        try await database.transaction { transaction in
            let sql = try #require(transaction as? any SQLDatabase)
            try await sql.raw("SET LOCAL statement_timeout = '10s'").run()
            let receipt = try await AuditRepository.recordMutation(.init(
                context: actor,
                action: .inferenceDefaultEligibilityChanged,
                scope: .platform,
                target: .init(id: team, version: "\(revision.uuidString.lowercased()):2:revoked")
            ), on: transaction)
            try await sql.raw("""
                INSERT INTO inference_platform_default_eligibility (default_revision, group_id, sequence, eligible, audit_id)
                VALUES (\(bind: revision), \(bind: team), 2, FALSE, \(bind: receipt.id))
                """)
                .run()
        }
    }

    private static func waitForBlockedRevocation(runtimeRole: String, on reader: any SQLDatabase) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            try await reader.raw("SELECT pg_stat_clear_snapshot()").run()
            let blocked = try await reader.raw("""
                SELECT pid FROM pg_stat_activity
                WHERE datname = current_database() AND usename = \(bind: runtimeRole)
                    AND pg_backend_pid() = ANY(pg_blocking_pids(pid))
                """)
                .first()
            if blocked != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(Bool(false), "Expected the direct revocation to wait on protected eligibility")
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires independent PostgreSQL runtime transactions"))
    func directRevocationWaitsForProtectedEligibility() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            let database = fixture.database
            let sql = try #require(database as? any SQLDatabase)
            let (service, access) = try await Self.fixture(on: database, registerRouteOn: fixture.admin)
            let team = try await GroupFixtures.createGroup(on: database).requireId()
            let initial = try await InferencePlatformDefault.read(on: sql)
            let revision = try await Self.selectDefault(previous: initial.revision, service: service, access: access)
            let grant = try await service.setPlatformDefaultEligibility(.init(
                groupID: team, defaultRevision: revision, expectedSequence: 0, eligible: true
            ), access: access)
            let route = try #require(service.configuredRoute(Self.routeID, for: team))
            let actor = try access.currentActor()
            let (protectedRead, startRevocation) = AsyncStream<Void>.makeStream()
            async let revocation: Void = {
                for await _ in protectedRead {
                    try await Self.revokeDirectly(team: team, revision: revision, actor: actor, on: database)
                }
            }()

            // Use the operator pool for the reader so the runtime writer gets a separate connection.
            try await fixture.operatorDatabase.transaction { transaction in
                defer { startRevocation.finish() }
                let reader = try #require(transaction as? any SQLDatabase)
                try await InferenceRouteRegistration.lock(Self.routeID, on: transaction)
                try await InferenceConnectionService.requireTeamRoute(
                    Self.routeID, route: route, groupID: team, defaultGrant: .init(revision: revision, sequence: grant.sequence), on: reader
                )
                startRevocation.yield(())
                try await Self.waitForBlockedRevocation(runtimeRole: fixture.role, on: reader)
            }
            try await revocation
            let current = try await InferencePlatformDefaultEligibility.read(groupID: team, defaultRevision: revision, on: sql)
            #expect(!current.eligible && current.sequence == 2)
        }
    }

    @Test
    func platformOnlyIdentityCanReviewAndSelectTheRegisteredRoute() async throws {
        let hasLiveRole = Mutex(true)
        try await TestApp.withApp(inferenceConnections: { app in
            let (service, _) = try await Self.fixture(on: app.db, hasLiveRole: { hasLiveRole.withLock { $0 } })
            return .init(service: service, authentication: nil)
        }) { app, researcherToken in
            let token = try await Self.operatorToken()
            let group = try await GroupFixtures.createGroup(on: app.db).requireId()
            let response = try await app.sendRequest(.GET, "\(Self.platformPath)/routes") { $0.bearerAuth(token) }
            try #require(response.status == .ok)
            #expect(response.headers.first(name: "Cache-Control") == "no-store")
            let inventory = try JSONDecoder().decode(Components.Schemas.PlatformInferenceRoutes.self, from: Data(buffer: response.body))
            let route = try #require(inventory.routes.first)
            #expect(route.active && route.routeId == Self.routeID && route.evidenceSHA256 == Self.digest)
            let teamAdmin = try #require(researcherToken)
            for request in Self.authRequests(group: group, revision: inventory.defaultSettings.revision) {
                try await request.expectStatus(.unauthorized, on: app, token: nil)
                try await request.expectStatus(.forbidden, on: app, token: teamAdmin)
            }
            let selected = try await app.sendRequest(.PUT, "\(Self.platformPath)/default-route") { request in
                request.bearerAuth(token)
                try request.encodeJSONBody(Components.Schemas.PlatformInferenceDefaultRouteInput(
                    expectedRevision: inventory.defaultSettings.revision,
                    selection: .init(routeId: route.routeId, routeGeneration: route.routeGeneration),
                    evidenceSHA256: route.evidenceSHA256
                ))
            }
            try #require(selected.status == .ok)
            let settings = try JSONDecoder().decode(Components.Schemas.PlatformInferenceDefault.self, from: Data(buffer: selected.body))
            #expect(settings.revision != inventory.defaultSettings.revision)
            #expect(settings.selection?.routeId == Self.routeID)

            try await Self.verifyTeamEligibility(group, revision: settings.revision, on: app, operatorToken: token)

            hasLiveRole.withLock { $0 = false }
            try await Self.verifyLiveRoleRevocation(group, revision: settings.revision, on: app, operatorToken: token)
        }
    }

    @Test
    func grantsArePerTeamAndPerReviewedDefaultRevision() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let (service, access) = try await Self.fixture(on: app.db)
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Eligible team").requireId()
            let other = try await GroupFixtures.createGroup(on: app.db, name: "Other team").requireId()
            let initial = try await InferencePlatformDefault.read(on: sql)
            let selected = try await Self.selectDefault(previous: initial.revision, service: service, access: access)
            let grant = InferenceConnectionService.PlatformDefaultEligibilityRequest(
                groupID: team, defaultRevision: selected, expectedSequence: 0, eligible: true
            )
            let granted = try await service.setPlatformDefaultEligibility(grant, access: access)
            #expect(granted.eligible && granted.sequence == 1)
            #expect(try await !InferencePlatformDefaultEligibility.read(groupID: other, defaultRevision: selected, on: sql).eligible)
            await #expect {
                try await service.setPlatformDefaultEligibility(grant, access: access)
            } throws: { ($0 as? ServerError)?.status == .conflict }
            let revoked = try await service.setPlatformDefaultEligibility(.init(
                groupID: team, defaultRevision: selected, expectedSequence: 1, eligible: false
            ), access: access)
            #expect(!revoked.eligible && revoked.sequence == 2)
            let replacement = try await Self.selectDefault(previous: selected, service: service, access: access)
            #expect(try await InferencePlatformDefaultEligibility.read(groupID: team, defaultRevision: replacement, on: sql).sequence == 0)
            await #expect(throws: InferenceConnectionService.Failure.policyChanged) {
                try await service.setPlatformDefaultEligibility(grant, access: access)
            }
            let audit = try await sql.raw("""
                SELECT target_id FROM audit_events WHERE action = 'inference.platform.default.eligibility.changed'
                """)
                .all()
            #expect(audit.count == 2)
            #expect(try audit.allSatisfy { try $0.decode(column: "target_id", as: UUID.self) == team })
        }
    }

    @Test
    func revokingAndRegrantingADefaultDoesNotReactivateAnOldConnection() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let (service, access) = try await Self.fixture(on: app.db)
            let team = try await GroupFixtures.createGroup(on: app.db, name: "Default route team").requireId()
            let initial = try await InferencePlatformDefault.read(on: sql)
            let selected = try await Self.selectDefault(previous: initial.revision, service: service, access: access)
            let grant = try await service.setPlatformDefaultEligibility(.init(
                groupID: team, defaultRevision: selected, expectedSequence: 0, eligible: true
            ), access: access)
            let actor = try access.currentActor()
            let defaultGrant = InferenceConnectionService.DefaultGrant(revision: selected, sequence: grant.sequence)
            let registration = InferenceConnectionService.ConnectionRegistration(
                groupID: team, routeID: Self.routeID, label: "Study authoring", defaultGrant: defaultGrant
            )
            let connection = try await app.db.transaction { try await service.insertConnection(registration, actor: actor, on: $0) }

            let readMetadata = {
                try await app.db.transaction { try await service.metadata(groupID: team, connectionID: connection, on: $0) }
            }
            let initialMetadata = try await readMetadata()
            #expect(initialMetadata.status == .awaitingCredential)

            let revocation = try await service.setPlatformDefaultEligibility(.init(
                groupID: team, defaultRevision: selected, expectedSequence: grant.sequence, eligible: false
            ), access: access)
            #expect(try await readMetadata().status == .unavailable)

            _ = try await service.setPlatformDefaultEligibility(.init(
                groupID: team, defaultRevision: selected, expectedSequence: revocation.sequence, eligible: true
            ), access: access)
            let staleMetadata = try await readMetadata()
            #expect(staleMetadata.status == .unavailable)
            await Self.expectHostedDenial(service, actor: actor, team: team, connection: connection)
            #expect(staleMetadata.label == initialMetadata.label)
            #expect(staleMetadata.routeID == initialMetadata.routeID)
        }
    }
}


extension InferencePlatformDefaultEligibilityTests {
    private static func rejectUnauditedAttempt(on sql: any SQLDatabase) async {
        await #expect {
            try await sql
                .raw("""
                    INSERT INTO inference_connection_check_attempts (
                        audit_id, credential_id, route_id, route_generation, route_revision, evidence_sha256,
                        upstream_allowance_id, reserved_at, reserved_input, reserved_output, settlement_digest
                    ) VALUES (\(bind: UUID()), \(bind: UUID()), 'probe', 1, 'test', \(bind: Self.digest),
                        'probe-allowance', unixepoch('now'), 128, 8, \(bind: Self.digest))
                    """)
                .run()
        } throws: { error in
            String(describing: error).contains("Inference check requires a new audit and available upstream allowance")
        }
    }

    @Test
    func sqliteCheckInsertGuardFailsClosedAcrossEligibilityRollback() async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            guard TestDatabase.sqliteDirectory(for: app) != nil else {
                return
            }
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("""
                INSERT INTO hosted_authoring_allowance_limits (id, daily_input, daily_output)
                VALUES ('probe-allowance', 128, 8)
                """)
                .run()
            await Self.rejectUnauditedAttempt(on: sql)

            let eligibility = CreateInferenceDefaultEligibility()
            try await eligibility.revert(on: app.db)
            await Self.rejectUnauditedAttempt(on: sql)
            try await eligibility.prepare(on: app.db)
            await Self.rejectUnauditedAttempt(on: sql)

            try await sql.raw("DELETE FROM hosted_authoring_allowance_limits WHERE id = 'probe-allowance'").run()
            try await app.autoRevert()
            let remaining = try await sql.raw("""
                SELECT name FROM sqlite_schema WHERE name NOT GLOB 'sqlite_*' AND tbl_name <> '_fluent_migrations' LIMIT 1
                """)
                .first()
            #expect(remaining == nil)
        }
    }
}


extension InferencePlatformDefaultEligibilityTests {
    static func platformAccess(
        hasLiveRole: @escaping @Sendable () -> Bool = { true }
    ) async throws -> (AuthorizationService, PlatformAdministrationAccess) {
        let authorization = AuthorizationService(
            platformAuthority: .init { actor in
                .init(issuer: actor.issuer, subject: actor.subject, enabled: true, roles: hasLiveRole() ? [Self.role] : [])
            },
            platformAdminRole: Self.role
        )
        let context = AuthContext(
            issuer: "https://identity.example",
            subject: "platform-operator",
            email: "",
            roles: [Self.role],
            realm: .researcher,
            participantRole: TestApp.participantRole,
            executingClientID: "trove-cli",
            clientAccess: .interactive,
            tokenExpiresAt: .distantFuture
        )
        let access = try await AuthContext.$current.withValue(context) {
            try await authorization.preparePlatformAdministration(role: Self.role)
        }
        return (authorization, access)
    }

    static func authRequests(
        group: UUID = dummyUUID,
        revision: String = dummyUUID.uuidString,
        grantSequence: String = "0",
        eligible: Bool = true
    ) -> [AuthRouteRequest] {
        let defaultRoute = "\(platformPath)/default-route"
        return [
            .init(.GET, "\(platformPath)/routes"),
            .init(.PUT, defaultRoute, body: Components.Schemas.PlatformInferenceDefaultRouteInput(
                expectedRevision: revision, selection: .init(routeId: routeID, routeGeneration: "1"), evidenceSHA256: digest
            )),
            .init(.GET, "\(defaultRoute)/teams?defaultRevision=\(revision)"),
            .init(.PUT, "\(defaultRoute)/teams/\(group)", body: Components.Schemas.PlatformInferenceDefaultEligibilityInput(
                expectedRevision: revision, expectedGrantSequence: grantSequence, eligible: eligible
            ))
        ]
    }

    private static func verifyLiveRoleRevocation(
        _ group: UUID, revision revisionString: String, on app: Application, operatorToken: String
    ) async throws {
        for request in Self.authRequests(group: group, revision: revisionString, grantSequence: "1", eligible: false) {
            try await request.expectStatus(.forbidden, on: app, token: operatorToken, noStore: true)
        }
        let sql = try #require(app.db as? any SQLDatabase)
        let revision = try revisionString.requireId()
        #expect(try await InferencePlatformDefault.read(on: sql).revision == revision)
        let grant = try await InferencePlatformDefaultEligibility.read(groupID: group, defaultRevision: revision, on: sql)
        #expect(grant.eligible && grant.sequence == 1)
    }

    private static func verifyTeamEligibility(_ group: UUID, revision: String, on app: Application, operatorToken: String) async throws {
        let teamsPath = "\(platformPath)/default-route/teams"
        let update = AuthRouteRequest(.PUT, "\(teamsPath)/\(group)", body: Components.Schemas.PlatformInferenceDefaultEligibilityInput(
            expectedRevision: revision, expectedGrantSequence: "0", eligible: true
        ))
        try await update.expectStatus(.ok, on: app, token: operatorToken, noStore: true)
        let page = try await app.sendRequest(.GET, "\(teamsPath)?defaultRevision=\(revision)") { $0.bearerAuth(operatorToken) }
        try #require(page.status == .ok)
        let teams = try JSONDecoder().decode(Components.Schemas.PlatformInferenceDefaultTeamPage.self, from: Data(buffer: page.body)).teams
        #expect(teams.first { $0.groupId == group.uuidString }?.eligible == true)
    }
}
