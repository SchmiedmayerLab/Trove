// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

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


extension HostedAuthoringFlowTests {
    struct HostedJobTarget {
        let studyID: UUID
        let jobID: String
        let revision: UUID
        let componentID: UUID
        let connectionID: String

        var collection: String { "\(apiBasePath)/studies/\(studyID)/authoring-jobs" }
        var item: String { "\(collection)/\(jobID)" }

        func hostedRequest() -> AuthRouteRequest {
            let input = Components.Schemas.HostedAuthoringCandidateInput(
                requestId: UUID().uuidString, connectionId: connectionID, componentId: componentID.uuidString
            )
            return .init(.POST, "\(item)/hosted-candidate", body: input, ifMatch: revision)
        }

        func requests(
            source: Components.Schemas.AuthoringSourceInput? = nil, proposal: Components.Schemas.AuthoringCandidateInput? = nil
        ) -> (create: AuthRouteRequest, existing: [AuthRouteRequest]) {
            (
                .init(.POST, collection, body: source, ifMatch: revision),
                [
                    .init(.GET, item),
                    .init(.POST, "\(item)/cancel"),
                    .init(.POST, "\(item)/extraction"),
                    .init(.POST, "\(item)/candidate", body: proposal),
                    hostedRequest()
                ]
            )
        }
    }

    static func authRequests() -> [AuthRouteRequest] {
        let requests = HostedJobTarget(
            studyID: dummyUUID,
            jobID: dummyUUID.uuidString,
            revision: dummyUUID,
            componentID: dummyUUID,
            connectionID: dummyUUID.uuidString
        ).requests()
        return [requests.create] + requests.existing
    }

    static func verifyJobAuthorization(
        _ document: HostedAuthoringInference.Document, target: HostedJobTarget, on app: Application, owner: String
    ) async throws {
        let source = Components.Schemas.AuthoringSourceInput(
            requestId: UUID().uuidString, format: document.format, sourceBase64: document.bytes.base64EncodedString()
        )
        var proposal = try AuthoringJobTests.weeklyProposal()
        proposal.componentId = target.componentID.uuidString
        let requests = target.requests(source: source, proposal: proposal)

        let keys = JWTKeyCollection()
        await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
        let outsider = try await TestApp.signToken(keys: keys, subject: "outsider", roles: [], groups: ["/Other/admin"])
        let participant = try await TestApp.signToken(
            keys: keys, realm: .participant, subject: "participant", roles: [TestApp.participantRole], groups: [], clientID: "trove-app"
        )
        let teammate = try await TestApp.signToken(keys: keys, subject: "teammate", roles: [], groups: ["/Test Group/admin"])
        for request in [requests.create] + requests.existing {
            try await request.expectStatus(.unauthorized, on: app, token: nil)
            try await request.expectStatus(.forbidden, on: app, token: outsider)
            try await request.expectStatus(.forbidden, on: app, token: participant)
        }
        for request in requests.existing {
            try await request.expectStatus(.notFound, on: app, token: teammate)
        }
        // A member without edit access creates and works on no job; reading or cancelling another's job finds none.
        let reader = try await TestApp.signToken(
            keys: keys, subject: "reader", roles: [], groups: ["/Test Group/researcher", "/Test Group/data-reader"]
        )
        try await requests.create.expectStatus(.forbidden, on: app, token: reader)
        for request in requests.existing {
            let reads = request.method == .GET || request.path.hasSuffix("/cancel")
            try await request.expectStatus(reads ? .notFound : .forbidden, on: app, token: reader)
        }
        let read = try await AuthRouteRequest(.GET, target.item).send(on: app, token: owner)
        try #require(read.status == .ok)
        #expect(try Self.decoder().decode(Components.Schemas.AuthoringJob.self, from: Data(buffer: read.body)).status == .extracted)
        #expect(try await AuthoringJobRecord.query(on: app.db).count() == 1)
    }
}

extension HostedAuthoringFlowTests {
    enum ClaimWait: CaseIterable {
        case availableAllowance, exhaustedAllowance, ineligibleSettings

        func prepare(route: InferenceServingConfiguration.Route, service: InferenceConnectionService) async throws {
            let sql = try #require(service.database as? any SQLDatabase)
            switch self {
            case .availableAllowance:
                break
            case .exhaustedAllowance:
                try await sql.raw("UPDATE hosted_authoring_allowance_limits SET daily_input = 1 WHERE id = \(bind: route.upstreamAllowanceID)").run()
            case .ineligibleSettings:
                let prior = try await InferencePlatformDefault.read(on: sql)
                let (_, access) = try await InferencePlatformDefaultEligibilityTests.platformAccess()
                _ = try await service.setPlatformDefault(.init(
                    expectedRevision: prior.revision, routeID: route.id, generation: route.generation, evidenceSHA256: route.evidenceSHA256()
                ), access: access)
            }
        }

        func verifyRoleLoss(
            _ request: AuthRouteRequest,
            app: Application,
            token: String?,
            allowanceID: String,
            setGranted: @escaping @Sendable (Bool, any Database) async throws -> Void
        ) async throws {
            let waiting = try await app.db.transaction { held in
                let holder = try #require(held as? any SQLDatabase)
                let blockedQuery: String
                switch self {
                case .availableAllowance, .exhaustedAllowance:
                    try await HostedAuthoringUsage.lockAllowance(allowanceID, on: held, sql: holder)
                    blockedQuery = "pg_catalog.pg_advisory_xact_lock("
                case .ineligibleSettings:
                    try await holder.raw("SELECT singleton FROM inference_platform_default WHERE singleton = 1 FOR UPDATE").run()
                    blockedQuery = "FROM inference_platform_default WHERE singleton = 1 FOR SHARE"
                }
                let waiting = Task { try await request.send(on: app, token: token).status }
                do {
                    try await InferenceConnectionServiceTests.waitForCredentialLock(on: holder)
                    let blocked = holder.raw("""
                        SELECT query FROM pg_stat_activity WHERE datname = current_database() AND pg_backend_pid() = ANY(pg_blocking_pids(pid))
                        """)
                    let waiter = try #require(try await blocked.first())
                    try #require(try waiter.decode(column: "query", as: String.self).contains(blockedQuery))
                    // The removal commits with the held transaction, before the request reads the membership.
                    try await setGranted(false, held)
                } catch {
                    waiting.cancel()
                    throw error
                }
                return waiting
            }
            #expect(try await waiting.value == .forbidden)
            try await setGranted(true, app.db)
            switch self {
            case .availableAllowance: break
            case .exhaustedAllowance: try await request.expectStatus(.tooManyRequests, on: app, token: token)
            case .ineligibleSettings: try await request.expectStatus(.serviceUnavailable, on: app, token: token)
            }
        }
    }

    private static func checkHostedRoleLoss(wait: ClaimWait? = nil) async throws {
        let document = try Data(contentsOf: AuthoringJobTests.fixtures.appending(path: "weekly.docx"))
        let proposal = try String(contentsOf: AuthoringJobTests.fixtures.appending(path: "weekly.json"), encoding: .utf8)
        let fixture = Fixture(document: .init(bytes: document, format: .docx), proposal: proposal)
        let connections = Mutex<InferenceConnectionService?>(nil)
        let teamID = UUID()
        let initial = Self.authority
        let override = Mutex<GrantorAuthorityProvider?>(nil)
        try await HostedAuthoringLoopback.withProvider(configure: { Self.configureProvider($0, fixture: fixture) }) { _, endpoint, policy in
            let route = Self.route(endpoint: endpoint, ownerGroupID: teamID)
            try await TestApp.withApp(
                token: .researcher(groups: Self.memberships),
                validator: QuestionnaireWorkerReply.validator(),
                grantorAuthority: .init { actor in try await (override.withLock { $0 } ?? initial).fetch(actor) },
                authoringExtractor: .init { _, _ in .synthetic(try AuthoringJobTests.passages()) },
                inferenceConnections: {
                    let runtime = try await Self.hostedRuntime(fixture.vault, app: $0, route: route, policy: policy)
                    connections.withLock { $0 = runtime.service }
                    return runtime
                }
            ) { app, token in
                let target = try await Self.hostedTarget(fixture, route: route, app: app, token: token)
                let request = target.hostedRequest()
                let setupAudits = try await Self.disclosureIDs(on: app.db)
                try #require(!setupAudits.isEmpty)
                if let wait {
                    try await wait.prepare(route: route, service: #require(connections.withLock { $0 }))
                    try await wait.verifyRoleLoss(request, app: app, token: token, allowanceID: route.upstreamAllowanceID) { granted, database in
                        try await Self.setMembership(granted, in: teamID, on: database)
                    }
                } else {
                    let id = try #require(UUID(uuidString: target.connectionID))
                    try await InferenceConnectionLiveRoleTests.withRoleLoss(on: app, group: teamID, connection: id, isArmed: { true }) { service in
                        override.withLock { $0 = service.grantorAuthority }
                        defer { override.withLock { $0 = nil } }
                        let response = try await request.send(on: app, token: token)
                        #expect(response.status == .forbidden)
                    }
                }
                try await Self.expectNoHostedDisclosure(fixture, since: setupAudits, on: app.db)
            }
        }
    }

    /// Removes the researcher's membership while a request waits, or restores it afterwards.
    private static func setMembership(_ granted: Bool, in team: UUID, on database: any Database) async throws {
        if granted {
            try await TeamFixtures.grant(memberships, on: database)
        } else {
            try await TeamFixtures.removeMembership(from: team, on: database)
        }
    }

    private static func disclosureIDs(on database: any Database) async throws -> Set<UUID> {
        let sql = try #require(database as? any SQLDatabase)
        let rows = try await sql.raw("SELECT id FROM audit_events WHERE action = 'authoring.job.disclosure'").all()
        return try Set(rows.map { try $0.decode(column: "id", as: UUID.self) })
    }

    private static func expectNoHostedDisclosure(_ fixture: Fixture, since setupAudits: Set<UUID>, on database: any Database) async throws {
        #expect(await fixture.vault.reads == 0)
        #expect(await fixture.vault.sends == 0)
        let sql = try #require(database as? any SQLDatabase)
        let attempt = try await sql.raw("SELECT audit_id FROM hosted_authoring_attempts").first()
        #expect(attempt == nil)
        #expect(try await disclosureIDs(on: database) == setupAudits)
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires PostgreSQL lock waits"), arguments: ClaimWait.allCases)
    func hostedTeamCredentialDeniesRevokedRoleAfterClaimWait(wait: ClaimWait) async throws {
        try await Self.checkHostedRoleLoss(wait: wait)
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") == nil, "Requires SQLite writer contention"), .timeLimit(.minutes(1)))
    func hostedTeamCredentialDeniesRoleLossWhileHoldingSQLiteWriter() async throws {
        try await Self.checkHostedRoleLoss()
    }
}
