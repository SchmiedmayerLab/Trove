// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import SQLKit
import Synchronization
import Testing
@testable import TroveServer
import Vapor


struct InferenceConnectionServiceTests {
    final class Fixture: Sendable {
        static let teamID = UUID()
        private let startCount = Mutex(0)
        let revokeOnSecondSend: Bool

        var starts: Int { startCount.withLock { $0 } }

        init(revokeOnSecondSend: Bool) {
            self.revokeOnSecondSend = revokeOnSecondSend
        }

        func fetch(_ actor: AuditActor) -> GrantorAuthority {
            let revoked = revokeOnSecondSend && starts >= 2
            return .init(
                issuer: actor.issuer,
                subject: actor.subject,
                enabled: true,
                roles: [TestApp.researcherRole],
                groupMemberships: (revoked ? ["/Inference/researcher"] : ["/Inference/admin", "/Inference/principal-investigator"])
                    .map { .init(path: $0, parentID: Self.teamID) }
            )
        }

        func startCredential(resource: String) -> ManagedInferenceCredentialStore.PendingResponse {
            let version = startCount.withLock {
                $0 += 1
                return $0
            }
            let body = Data("""
                {"name":"\(resource)/versions/\(version)","state":"ENABLED"}
                """.utf8)
            return .init(response: { body }, cancel: {})
        }
    }

    @Test
    func restoredRouteValuesDoNotResurrectAnOldApproval() async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, id: Fixture.teamID, name: "Inference").requireId()
            let original = try await Self.service(fixture, database: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            try await AuthContext.$current.withValue(Self.actor(investigator: true)) {
                let connection = try await original.create(groupID: group, routeID: "registered", label: "Study authoring")
                _ = try await original.rotate(groupID: group, connectionID: connection, credential: Data("synthetic-fixture".utf8))
                let old = try await original.approvePolicy(
                    groupID: group, connectionID: connection, request: Self.approval(validUntil: Date().addingTimeInterval(300))
                )
                try await sql.raw("""
                    UPDATE inference_route_registrations SET generation = 2, route_revision = 'later' WHERE route_id = 'registered'
                    """)
                    .run()
                try await sql.raw("""
                    UPDATE inference_route_registrations SET generation = 3, route_revision = 'approved-revision' WHERE route_id = 'registered'
                    """)
                    .run()
                await #expect(throws: InferenceConnectionService.Failure.policyChanged) {
                    try await original.validateRouteRegistrations()
                }
                let current = try Self.configuredService(fixture, database: app.db, generation: 3)
                try await Self.verifyNewGeneration(current, database: app.db, group: group, connection: connection, previous: old.id)
            }
        }
    }

    @Test
    func groupMetadataReportsOnlyConnectionStateAndMaskedCredential() async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, id: Fixture.teamID, name: "Inference").requireId()
            let service = try await Self.service(fixture, database: app.db)
            try await AuthContext.$current.withValue(Self.actor(investigator: true)) {
                let connection = try await service.create(groupID: group, routeID: "registered", label: "Study authoring")
                let created = try await service.metadata(groupID: group, connectionID: connection)
                #expect(created.status == .awaitingCredential)
                #expect(created.credentialRevision == nil && created.lastFour == nil)
                let revision = try await service.rotate(groupID: group, connectionID: connection, credential: Data("synthetic-fixture".utf8))
                let configured = try await service.metadata(groupID: group, connectionID: connection)
                #expect(configured.status == .awaitingApproval)
                #expect(configured.credentialRevision == revision && configured.lastFour == "ture")
                #expect(configured.approval == nil)
                #expect(configured.routeRevision == "approved-revision")
                #expect(configured.evidenceSHA256 == String(repeating: "a", count: 64))
                for request in [
                    Self.approval(validUntil: Date().addingTimeInterval(60), routeRevision: "earlier-revision"),
                    Self.approval(validUntil: Date().addingTimeInterval(60), evidenceSHA256: String(repeating: "b", count: 64))
                ] {
                    await #expect(throws: InferenceConnectionService.Failure.policyChanged) {
                        try await service.approvePolicy(groupID: group, connectionID: connection, request: request)
                    }
                }
                _ = try await service.approvePolicy(
                    groupID: group, connectionID: connection, request: Self.approval(validUntil: Date().addingTimeInterval(60))
                )

                let ready = try await service.metadata(groupID: group, connectionID: connection)
                #expect(ready.status == .ready)
                #expect(ready.approval?.routeRevision == configured.routeRevision)
                try await service.disable(groupID: group, connectionID: connection)
                let disabled = try await service.metadata(groupID: group, connectionID: connection)
                #expect(disabled.status == .disabled && disabled.disabledAt != nil)
            }
        }
    }

    /// A suffix of a credential shorter than eight bytes would reveal half of it or more, so none is stored or reported.
    @Test
    func credentialsShorterThanEightBytesHaveNoSuffix() async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, id: Fixture.teamID, name: "Inference").requireId()
            let service = try await Self.service(fixture, database: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            try await AuthContext.$current.withValue(Self.actor(investigator: true)) {
                let connection = try await service.create(groupID: group, routeID: "registered", label: "Study authoring")
                for (credential, suffix) in [("k", nil), ("seven-7", nil), ("eight-88", "t-88"), ("short", nil)] as [(String, String?)] {
                    let revision = try await service.rotate(groupID: group, connectionID: connection, credential: Data(credential.utf8))
                    let metadata = try await service.metadata(groupID: group, connectionID: connection)
                    #expect(metadata.credentialRevision == revision)
                    #expect(metadata.lastFour == suffix, "\(credential.utf8.count) bytes")
                }
                let stored = try await sql.raw("SELECT last_four FROM inference_credential_versions").all()
                    .map { try $0.decode(column: "last_four", as: String?.self) }
                #expect(stored.count == 4)
                #expect(stored.compactMap(\.self) == ["t-88"])
            }
        }
    }

    /// An approval whose validity ended admits nothing, and the connection reports that it awaits a new approval.
    @Test
    func approvalPastItsValidityEndAdmitsNothing() async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, id: Fixture.teamID, name: "Inference").requireId()
            let service = try await Self.service(fixture, database: app.db)
            let connection = try await AuthContext.$current.withValue(Self.actor()) {
                try await service.create(groupID: group, routeID: "registered", label: "Study authoring")
            }
            _ = try await AuthContext.$current.withValue(Self.actor()) {
                try await service.rotate(groupID: group, connectionID: connection, credential: Data("synthetic-first".utf8))
            }
            let end = Date().addingTimeInterval(5)
            let approval = try await AuthContext.$current.withValue(Self.actor(investigator: true)) {
                try await service.approvePolicy(groupID: group, connectionID: connection, request: Self.approval(validUntil: end))
            }
            let admitted = try await app.db.transaction {
                try await service.approvedCredential(groupID: group, connectionID: connection, on: $0) { _, _ in Self.actor().auditContext }
            }
            #expect(admitted.approvalID == approval.id)

            try await Task.sleep(until: .now + .seconds(max(0, end.timeIntervalSinceNow) + 0.2), clock: .continuous)
            await #expect(throws: InferenceConnectionService.Failure.unavailable) {
                try await app.db.transaction {
                    try await service.approvedCredential(groupID: group, connectionID: connection, on: $0) { _, _ in Self.actor().auditContext }
                }
            }
            let expired = try await AuthContext.$current.withValue(Self.actor(investigator: true)) {
                try await service.metadata(groupID: group, connectionID: connection)
            }
            #expect(expired.status == .awaitingApproval && expired.approval == nil)
            #expect(fixture.starts == 1)
        }
    }

    @Test
    func admissionRequiresSeparateCurrentApprovalAndEnabledConnection() async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, id: Fixture.teamID, name: "Inference").requireId()
            let service = try await Self.service(fixture, database: app.db)
            let end = Date().addingTimeInterval(300)
            let connection = try await AuthContext.$current.withValue(Self.actor()) {
                try await service.create(groupID: group, routeID: "registered", label: "Study authoring")
            }
            let revision = try await AuthContext.$current.withValue(Self.actor()) {
                try await service.rotate(groupID: group, connectionID: connection, credential: Data("synthetic-first".utf8))
            }
            await #expect(throws: InferenceConnectionService.Failure.unavailable) {
                try await app.db.transaction {
                    try await service.approvedCredential(groupID: group, connectionID: connection, on: $0) { _, _ in Self.actor().auditContext }
                }
            }
            await #expect {
                try await AuthContext.$current.withValue(Self.actor()) {
                    try await service.approvePolicy(
                        groupID: group, connectionID: connection, request: Self.approval(validUntil: end)
                    )
                }
            } throws: { ($0 as? ServerError)?.status == .forbidden }
            try await Self.approveRevokeAndDisable(service, database: app.db, group: group, connection: connection, revision: revision)
            #expect(fixture.starts == 1)
        }
    }


    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires independent PostgreSQL row locks"))
    func aTokenThatExpiresWhileWaitingForTheConnectionLockCannotDispatch() async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, id: Fixture.teamID, name: "Inference").requireId()
            let service = try await Self.service(fixture, database: app.db)
            let connection = try await AuthContext.$current.withValue(Self.actor()) {
                try await service.create(groupID: group, routeID: "registered", label: "Study authoring")
            }
            let competing = try await app.db.transaction { held in
                let sql = try #require(held as? any SQLDatabase)
                try await sql.raw("SELECT id FROM inference_connections WHERE id = \(bind: connection) FOR UPDATE").run()
                let actor = Self.actor(expiresAt: Date().addingTimeInterval(3))
                let request = Task {
                    try await AuthContext.$current.withValue(actor) {
                        try await service.rotate(groupID: group, connectionID: connection, credential: Data("synthetic-fixture".utf8))
                    }
                }
                do {
                    try await Self.waitForCredentialLock(on: sql)
                    try await Task.sleep(for: .seconds(3))
                } catch {
                    request.cancel()
                    throw error
                }
                return request
            }
            await #expect {
                try await competing.value
            } throws: { ($0 as? ServerError)?.status == .forbidden }
            #expect(fixture.starts == 0)
            let sql = try #require(app.db as? any SQLDatabase)
            let rows = try await sql.raw("SELECT id FROM inference_credential_versions WHERE connection_id = \(bind: connection)").all()
            #expect(rows.isEmpty)
        }
    }

    @Test
    func revokedCredentialManagerCannotActivateNewlyConfirmedVersion() async throws {
        let fixture = Fixture(revokeOnSecondSend: true)
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, id: Fixture.teamID, name: "Inference").requireId()
            let service = try await Self.service(fixture, database: app.db)
            try await AuthContext.$current.withValue(Self.actor()) {
                let connection = try await service.create(groupID: group, routeID: "registered", label: "Study authoring")
                _ = try await service.rotate(groupID: group, connectionID: connection, credential: Data("synthetic-first".utf8))
                await #expect {
                    try await service.rotate(groupID: group, connectionID: connection, credential: Data("synthetic-second".utf8))
                } throws: { ($0 as? ServerError)?.status == .forbidden }
                let sql = try #require(app.db as? any SQLDatabase)
                let rows = try await sql.raw("""
                    SELECT state FROM inference_credential_versions WHERE connection_id=\(bind: connection) ORDER BY secret_version
                    """)
                    .all()
                #expect(try rows.map { try $0.decode(column: "state", as: String.self) } == ["active", "orphan"])
                let receipts = try await sql.raw("""
                    SELECT id FROM audit_events WHERE group_id=\(bind: group) AND action='inference.credential.activated'
                    """)
                    .all()
                #expect(receipts.count == 1)
            }
            #expect(fixture.starts == 2)
        }
    }
}

extension InferenceConnectionServiceTests {
    private static func verifyNewGeneration(
        _ service: InferenceConnectionService, database: any Database, group: UUID, connection: UUID, previous: UUID
    ) async throws {
        try await service.validateRouteRegistrations()
        #expect(try await service.metadata(groupID: group, connectionID: connection).status == .awaitingApproval)
        await #expect(throws: InferenceConnectionService.Failure.unavailable) {
            try await database.transaction {
                try await service.approvedCredential(groupID: group, connectionID: connection, on: $0) { _, _ in Self.actor().auditContext }
            }
        }
        let new = try await service.approvePolicy(
            groupID: group,
            connectionID: connection,
            request: Self.approval(validUntil: Date().addingTimeInterval(300), routeGeneration: 3)
        )
        #expect(new.id != previous && new.routeGeneration == 3)
        let selected = try await database.transaction {
            try await service.approvedCredential(groupID: group, connectionID: connection, on: $0) { _, _ in Self.actor().auditContext }
        }
        #expect(selected.approvalID == new.id && selected.routeGeneration == 3)
    }

    static func waitForCredentialLock(on sql: any SQLDatabase) async throws {
        let limit = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < limit {
            try await sql.raw("SELECT pg_stat_clear_snapshot()").run()
            let waiting = try await sql.raw("""
                SELECT pid FROM pg_stat_activity
                WHERE datname = current_database() AND pid <> pg_backend_pid()
                    AND pg_backend_pid() = ANY(pg_blocking_pids(pid))
                """)
                .first()
            if waiting != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(Bool(false), "Expected the credential request to wait on the held lock")
    }

    private static func requireFirstTeamVersion(_ credential: InferenceConnectionService.ApprovedCredential) throws {
        guard case .team(let team) = credential.source else {
            throw InferenceConnectionService.Failure.unavailable
        }
        #expect(team.reference.version == 1)
    }

    private static func approveRevokeAndDisable(
        _ service: InferenceConnectionService, database: any Database, group: UUID, connection: UUID, revision: UUID
    ) async throws {
        let end = Date().addingTimeInterval(300)
        try await AuthContext.$current.withValue(Self.actor(investigator: true)) {
            let approval = try await service.approvePolicy(
                groupID: group, connectionID: connection, request: Self.approval(validUntil: end)
            )
            let selected = try await database.transaction {
                try await service.approvedCredential(groupID: group, connectionID: connection, on: $0) { _, _ in Self.actor().auditContext }
            }
            #expect(selected.approvalID == approval.id)
            #expect(selected.source.revision == revision)
            try Self.requireFirstTeamVersion(selected)
            try await Self.verifyPrincipalScope(service, database: database, group: group, connection: connection)
            await #expect(throws: InferenceConnectionService.Failure.unavailable) {
                try await database.transaction {
                    try await service.approvedCredential(
                        groupID: group, connectionID: connection, on: $0
                    ) { _, _ in Self.actor(investigator: true).auditContext }
                }
            }
            try await service.revokePolicy(groupID: group, connectionID: connection, approvalID: approval.id)
            await #expect(throws: InferenceConnectionService.Failure.unavailable) {
                try await database.transaction {
                    try await service.approvedCredential(groupID: group, connectionID: connection, on: $0) { _, _ in Self.actor().auditContext }
                }
            }
            _ = try await service.approvePolicy(
                groupID: group, connectionID: connection, request: Self.approval(validUntil: end)
            )
            try await service.disable(groupID: group, connectionID: connection)
            await #expect(throws: InferenceConnectionService.Failure.unavailable) {
                try await database.transaction {
                    try await service.approvedCredential(groupID: group, connectionID: connection, on: $0) { _, _ in Self.actor().auditContext }
                }
            }
        }
    }

    private static func verifyPrincipalScope(
        _ service: InferenceConnectionService, database: any Database, group: UUID, connection: UUID
    ) async throws {
        let manager = Self.actor().auditContext.actor
        let otherRealm = AuditActor(issuer: "https://other.example/realm", subject: manager.subject)
        let reviewer = Self.actor(investigator: true).auditContext.actor
        let delegated = AuditEvent.Context(
            actor: reviewer, initiator: manager, executingClientID: "draft-editor", delegationID: UUID()
        )
        let approved = try await database.transaction {
            try await service.approvedCredential(groupID: group, connectionID: connection, on: $0) { _, _ in delegated }
        }
        try Self.requireFirstTeamVersion(approved)
        for rejected in [
            AuditEvent.Context(actor: otherRealm),
            AuditEvent.Context(actor: manager, initiator: reviewer, executingClientID: "draft-editor", delegationID: UUID()),
            AuditEvent.Context(actor: manager, executingClientID: "draft-editor", delegationID: UUID())
        ] {
            await #expect(throws: InferenceConnectionService.Failure.unavailable) {
                try await database.transaction {
                    try await service.approvedCredential(groupID: group, connectionID: connection, on: $0) { _, _ in rejected }
                }
            }
        }
    }

    private static func approval(
        validUntil: Date,
        routeGeneration: Int64 = 1,
        routeRevision: String = "approved-revision",
        evidenceSHA256: String = String(repeating: "a", count: 64)
    ) -> InferenceConnectionService.PolicyApprovalRequest {
        .init(
            routeGeneration: routeGeneration,
            routeRevision: routeRevision,
            evidenceSHA256: evidenceSHA256,
            validUntil: validUntil,
            allowedActors: [Self.actor().auditContext.actor]
        )
    }

    static func actor(investigator: Bool = false, expiresAt: Date = .distantFuture) -> AuthContext {
        .init(
            issuer: "https://identity.example/realm",
            subject: investigator ? "reviewer" : "manager",
            email: "",
            roles: [TestApp.researcherRole],
            groups: ["/Inference/admin"] + (investigator ? ["/Inference/principal-investigator"] : []),
            researcherRole: TestApp.researcherRole,
            participantRole: "participant",
            tokenExpiresAt: expiresAt
        )
    }

    static func service(
        _ fixture: Fixture,
        database: any Database,
        ownerGroupID: UUID? = nil,
        platformCredentialVault: InferenceConnectionService.Route.PlatformCredentialVault? = nil
    ) async throws -> InferenceConnectionService {
        let sql = try #require(database as? any SQLDatabase)
        let digest = String(repeating: "a", count: 64)
        try await sql.raw("""
            INSERT INTO inference_route_registrations (route_id, generation, route_revision, evidence_sha256, upstream_allowance_id)
            VALUES ('registered', 1, 'approved-revision', \(bind: digest), 'synthetic-pool')
            """)
            .run()
        let service = try configuredService(
            fixture, database: database, generation: 1, ownerGroupID: ownerGroupID, platformCredentialVault: platformCredentialVault
        )
        try await service.validateRouteRegistrations()
        return service
    }

    static func configuredService(
        _ fixture: Fixture,
        database: any Database,
        generation: Int64,
        routeID: String = "registered",
        ownerGroupID: UUID? = nil,
        platformTeams: Set<UUID> = [],
        evidence: String = String(repeating: "a", count: 64),
        secretID: String = "synthetic",
        platformCredentialVault: InferenceConnectionService.Route.PlatformCredentialVault? = nil,
        beforeAuthority: @escaping @Sendable () async throws -> Void = {},
        beforePrepare: @escaping @Sendable () async throws -> Void = {}
    ) throws -> InferenceConnectionService {
        let encryption = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let resource = try ManagedInferenceCredentialStore.Resource(projectNumber: 1, secretID: secretID)
        return InferenceConnectionService(
            database: database,
            authorization: AuthorizationService(grantorAuthority: .init {
                try await beforeAuthority()
                return fixture.fetch($0)
            }),
            routes: [
                Data(routeID.utf8): .init(
                    generation: generation,
                    revision: "approved-revision",
                    evidenceSHA256: evidence,
                    ownerGroupID: ownerGroupID,
                    platformTeams: platformTeams,
                    platformCredentialVault: platformCredentialVault
                ) { _, _ in
                    ManagedInferenceCredentialStore(resource: resource, encryption: encryption) { _, _, _ in
                        try await beforePrepare()
                        return .write { fixture.startCredential(resource: resource.name) }
                    }
                }
            ]
        )
    }
}

extension InferenceConnectionServiceTests {
    @Test
    func canonicallyEquivalentRouteIDCannotSelectAnotherRegistration() async throws {
        let configured = "route-\u{00E9}"
        let unconfigured = "route-e\u{0301}"
        #expect(configured == unconfigured && !configured.utf8.elementsEqual(unconfigured.utf8))
        let fixture = Fixture(revokeOnSecondSend: false)
        try await TestApp.withApp { app, _ in
            let database = app.db
            let group = try await GroupFixtures.createGroup(on: database, id: Fixture.teamID, name: "Inference").requireId()
            let sql = try #require(database as? any SQLDatabase)
            let digest = String(repeating: "a", count: 64)
            for routeID in [configured, unconfigured] {
                try await sql.raw("""
                    INSERT INTO inference_route_registrations (route_id, generation, route_revision, evidence_sha256, upstream_allowance_id)
                    VALUES (\(bind: routeID), 1, 'approved-revision', \(bind: digest), 'synthetic-pool')
                    """)
                    .run()
            }
            let service = try Self.configuredService(fixture, database: database, generation: 1, routeID: configured)
            try await service.validateRouteRegistrations()
            try await AuthContext.$current.withValue(Self.actor()) {
                await #expect(throws: InferenceConnectionService.Failure.unavailable) {
                    try await service.create(groupID: group, routeID: unconfigured, label: "Alias")
                }
                let created = try await service.create(groupID: group, routeID: configured, label: "Exact")
                #expect(try await service.metadata(groupID: group, connectionID: created).status == .awaitingCredential)
                let second = try Self.configuredService(fixture, database: database, generation: 1, routeID: unconfigured)
                let both = InferenceConnectionService(
                    database: database,
                    authorization: service.authorization,
                    routes: service.routes.merging(second.routes) { first, _ in first }
                )
                try await both.validateRouteRegistrations()
                #expect(both.routes.count == 2)
                let other = try await both.create(groupID: group, routeID: unconfigured, label: "Other")
                let stored = try await both.metadata(groupID: group, connectionID: other)
                #expect(stored.routeID.utf8.elementsEqual(unconfigured.utf8))
            }
        }
    }

    @Test
    func anotherTeamsRouteCannotCreateAConnectionOrCommand() async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        try await TestApp.withApp { app, _ in
            let group = try await GroupFixtures.createGroup(on: app.db, id: Fixture.teamID, name: "Inference").requireId()
            let service = try await Self.service(fixture, database: app.db, ownerGroupID: UUID())
            let target = InferenceConnectionService.CredentialTarget.create(routeID: "registered", label: "Study authoring")
            try await AuthContext.$current.withValue(Self.actor()) {
                await #expect(throws: InferenceConnectionService.Failure.unavailable) {
                    try await service.writeCredential(
                        groupID: group, target: target, credential: Data("synthetic-key".utf8), requestID: UUID(), authentication: authentication
                    )
                }
            }
            let sql = try #require(app.db as? any SQLDatabase)
            let counts: SQLQueryString = """
                SELECT (SELECT COUNT(*) FROM inference_connections)
                    + (SELECT COUNT(*) FROM inference_credential_commands)
                    + (SELECT COUNT(*) FROM audit_events WHERE action = 'inference.connection.created') AS writes
                """
            let row = try #require(try await sql.raw(counts).first())
            #expect(try row.decode(column: "writes", as: Int.self) == 0)
            #expect(fixture.starts == 0)
        }
    }
}
