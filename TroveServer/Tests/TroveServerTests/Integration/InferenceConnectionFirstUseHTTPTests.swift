// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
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


struct InferenceConnectionFirstUseHTTPTests {
    typealias Input = Components.Schemas.InferenceConnectionFirstUseInput
    private typealias Metadata = Components.Schemas.InferenceConnectionMetadata
    private typealias Shared = IntegrationCredentialRepositoryTests

    private final class Fixture: Sendable {
        let provider = InferenceConnectionServiceTests.Fixture(revokeOnSecondSend: false)
        let storeOpens = Mutex(0)
        let authorityCalls = Mutex(0)
        let teamAuthorityEnabled = Mutex(true)
        let service = Mutex<InferenceConnectionService?>(nil)
        let shared: Shared.Fixture
        let finalRefresh: FinalAuthorityRefresh?

        init(finalRefresh: FinalAuthorityRefresh? = nil) throws {
            let route = InferenceConnectionService.ReviewedCredentialRoute(id: "registered", generation: 1, evidenceSHA256: evidence)
            shared = Shared.Fixture(target: try route.target())
            self.finalRefresh = finalRefresh
        }

        func configure(_ app: Application) async throws -> InferenceConnectionHTTPRuntime {
            try await GroupFixtures.createGroup(on: app.db, id: group, name: "Inference")
            try await InferenceConnectionServiceTests.grantActors(on: app.db)
            let configured = try await InferenceConnectionServiceTests.service(provider, database: app.db)
            let original = try #require(configured.configuredRoute("registered", for: group))
            let route = InferenceConnectionService.Route(
                generation: original.generation,
                revision: original.revision,
                evidenceSHA256: original.evidenceSHA256,
                model: "fixture-model",
                platformCredentialVault: { _ in
                    Issue.record("First use and credential selection must not open the platform vault")
                    throw InferenceConnectionService.Failure.unavailable
                }
            ) { groupID, connectionID in
                self.storeOpens.withLock { $0 += 1 }
                return try await original.credentialStore(groupID, connectionID)
            }
            let authorization = AuthorizationService(
                grantorAuthority: .init { actor in
                    let count = self.authorityCalls.withLock {
                        $0 += 1
                        return $0
                    }
                    // First use fetches before locking, after locking, and before committing.
                    if count == 3 {
                        await self.finalRefresh?.pause()
                    }
                    // Losing team authority is modeled as a disabled account; roles are stored in Trove.
                    if !self.teamAuthorityEnabled.withLock({ $0 }) {
                        return .init(issuer: actor.issuer, subject: actor.subject, enabled: false)
                    }
                    if actor.subject == "removed-admin" || (actor.subject == "last-check" && count > 2) {
                        return .init(issuer: actor.issuer, subject: actor.subject, enabled: false, roles: [])
                    }
                    return self.provider.fetch(actor)
                },
                platformAuthority: .init { actor in
                    .init(issuer: actor.issuer, subject: actor.subject, enabled: true, roles: [role])
                }
            )
            let service = InferenceConnectionService(database: app.db, authorization: authorization, routes: [Data("registered".utf8): route])
            self.service.withLock { $0 = service }
            try await app.db.transaction { try await Shared.seed(self.shared, group: group, on: $0) }
            let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
            return .init(service: service, authentication: authentication)
        }

        func setDefault(on app: Application) async throws -> (UUID, PlatformAdministrationAccess) {
            let service = try #require(self.service.withLock { $0 })
            let context = AuthContext(
                issuer: "https://identity.example",
                subject: "fixture-operator",
                email: "",
                roles: [role],
                realm: .researcher,
                participantRole: TestApp.participantRole,
                executingClientID: "trove-cli",
                clientAccess: .interactive,
                tokenExpiresAt: .distantFuture
            )
            let access = try await service.authorization.preparePlatformAdministration(role: role, context: context)
            let sql = try #require(app.db as? any SQLDatabase)
            let previous = try await InferencePlatformDefault.read(on: sql)
            let selected = try await service.setPlatformDefault(.init(
                expectedRevision: previous.revision, routeID: "registered", generation: 1, evidenceSHA256: evidence
            ), access: access)
            try await setEligibility(selected.revision, sequence: 0, eligible: true, access: access)
            return (selected.revision, access)
        }

        func setEligibility(_ revision: UUID, sequence: Int64, eligible: Bool, access: PlatformAdministrationAccess) async throws {
            let service = try #require(self.service.withLock { $0 })
            _ = try await service.setPlatformDefaultEligibility(.init(
                groupID: group, defaultRevision: revision, expectedSequence: sequence, eligible: eligible
            ), access: access)
        }
    }

    private final class FinalAuthorityRefresh: Sendable {
        let reached = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()

        func pause() async {
            var waiter = release.stream.makeAsyncIterator()
            reached.continuation.yield(())
            _ = await waiter.next()
        }

        func create(_ body: Input, id: UUID, on app: Application, token: String) async throws -> TestingHTTPResponse {
            defer { reached.continuation.finish() }
            return try await InferenceConnectionFirstUseHTTPTests.put(body, id: id, on: app, token: token)
        }
    }

    private static let group = InferenceConnectionServiceTests.Fixture.teamID
    private static let role = "platform-first-use-fixture"
    static let groupPath = "\(apiBasePath)/groups/\(group)"
    static let collection = "\(groupPath)/inference-connections"
    static let evidence = String(repeating: "a", count: 64)

    @Test
    func firstUseReturnsInactiveReceiptAndSupportsBothCredentialPaths() async throws {
        let fixture = try Fixture()
        try await TestApp.withApp(token: .researcher(groups: ["/Inference/admin"]), inferenceConnections: { app in
            try await fixture.configure(app)
        }) { app, token in
            let admin = try #require(token)
            _ = try await fixture.setDefault(on: app)
            var body = try await Self.routeInput(on: app, token: admin)
            try #require(body.defaultGrant != nil)
            body.label = " Study authoring "
            let id = UUID()
            let receipt = try Self.decode(Metadata.self, try await Self.put(body, id: id, on: app, token: admin))
            #expect(receipt.connectionId == id.uuidString && receipt.status == .inactive)
            #expect(receipt.label == "Study authoring")
            #expect(receipt.credentialVersion == nil && receipt.last4 == nil && receipt.approval == nil)
            try await Self.verifyTeamRouteAuthorization(on: app, connectionID: id, input: body)
            try await Self.expectFirstUseRows(on: app, connections: 1, credentials: 0)

            let selection = try await Self.selectAssignment(fixture.shared, id: id, on: app, token: admin)
            let replay = try Self.decode(Metadata.self, try await Self.put(body, id: id, on: app, token: admin))
            #expect(replay == receipt)
            let selected = try await Self.selection(id, on: app, token: admin)
            #expect(selected.credentialSelectionId == selection && selected.selectedAssignment?.versionId == fixture.shared.version.uuidString)
            #expect(fixture.storeOpens.withLock { $0 } == 0 && fixture.provider.starts == 0)

            let ownID = UUID()
            _ = try await Self.put(body, id: ownID, on: app, token: admin)
            let rotated = try await app.sendRequest(.POST, "\(Self.collection)/\(ownID)/rotate-credential") { request in
                request.bearerAuth(admin)
                request.headers.add(name: "Idempotency-Key", value: UUID().uuidString)
                try request.encodeJSONBody(Components.Schemas.InferenceCredentialRotationInput(credential: "synthetic-fixture"))
            }
            try #require(rotated.status == .ok)
            let own = try Self.decode(Metadata.self, rotated)
            #expect(own.status == .inactive && own.credentialVersion != nil && own.approval == nil)
            #expect(fixture.storeOpens.withLock { $0 } == 1 && fixture.provider.starts == 1)
            try await Self.expectFirstUseRows(on: app, connections: 2, credentials: 1)
        }
    }
}


extension InferenceConnectionFirstUseHTTPTests {
    @Test
    func staleAuthorityEvidenceAndDefaultGrantHaveNoSideEffects() async throws {
        let fixture = try Fixture()
        try await TestApp.withApp(token: .researcher(groups: ["/Inference/admin"]), inferenceConnections: { app in
            try await fixture.configure(app)
        }) { app, token in
            let admin = try #require(token)
            let (revision, platform) = try await fixture.setDefault(on: app)
            let body = try await Self.routeInput(on: app, token: admin)
            let id = UUID()
            try await Self.expectForbiddenRequests(body, id: id, on: app, fixture: fixture)
            var stale = body
            stale.routeGeneration = "2"
            _ = try await Self.put(stale, id: id, on: app, token: admin, expecting: .conflict)
            stale = body
            stale.evidenceSHA256 = String(repeating: "b", count: 64)
            _ = try await Self.put(stale, id: id, on: app, token: admin, expecting: .conflict)
            stale = body
            stale.defaultGrant = nil
            _ = try await Self.put(stale, id: id, on: app, token: admin, expecting: .serviceUnavailable)
            try await Self.expectFirstUseRows(on: app, connections: 0, credentials: 0)

            _ = try await Self.put(body, id: id, on: app, token: admin)
            try await fixture.setEligibility(revision, sequence: 1, eligible: false, access: platform)
            try await fixture.setEligibility(revision, sequence: 2, eligible: true, access: platform)
            for attemptedID in [id, UUID()] {
                _ = try await Self.put(body, id: attemptedID, on: app, token: admin, expecting: .serviceUnavailable)
            }
            let fresh = try await Self.routeInput(on: app, token: admin)
            _ = try await Self.put(fresh, id: id, on: app, token: admin, expecting: .conflict)
            try await Self.expectFirstUseRows(on: app, connections: 1, credentials: 0)
            #expect(fixture.provider.starts == 0 && fixture.storeOpens.withLock { $0 } == 0)
        }
    }

    @Test
    func invalidEnvelopesAndCollisionsLeaveExistingConnectionsUntouched() async throws {
        let fixture = try Fixture()
        try await TestApp.withApp(token: .researcher(groups: ["/Inference/admin"]), inferenceConnections: { app in
            try await fixture.configure(app)
        }) { app, token in
            let admin = try #require(token)
            let body = try await Self.routeInput(on: app, token: admin)
            let id = UUID()
            try await Self.expectInvalidEnvelopes(id, on: app, token: admin)
            _ = try await Self.put(body, id: id, on: app, token: admin)
            var changed = body
            changed.label += " "
            _ = try await Self.put(changed, id: id, on: app, token: admin, expecting: .conflict)
            let other = try await Self.token(subject: "another-admin", groups: ["/Inference/admin"])
            _ = try await Self.put(body, id: id, on: app, token: other, expecting: .conflict)

            let legacy = try await app.sendRequest(.POST, Self.collection) { request in
                request.bearerAuth(admin)
                request.headers.add(name: "Idempotency-Key", value: UUID().uuidString)
                try request.encodeJSONBody(Components.Schemas.InferenceConnectionCreateInput(
                    routeId: body.routeId, label: body.label, credential: "synthetic-fixture", requestedPurpose: .questionnaireAuthoring
                ))
            }
            try #require(legacy.status == .created)
            let previous = try Self.decode(Metadata.self, legacy)
            let legacyID = try #require(UUID(uuidString: previous.connectionId))
            _ = try await Self.put(body, id: legacyID, on: app, token: admin, expecting: .conflict)
            let current = try await app.sendRequest(.GET, "\(Self.collection)/\(legacyID)") { $0.bearerAuth(admin) }
            #expect(current.status == .ok)
            #expect(try Self.decode(Metadata.self, current) == previous)
            try await Self.expectFirstUseRows(on: app, connections: 2, credentials: 1)
        }
    }

    @Test
    func duplicateJSONMembersLeaveDatabaseAndAuditUnchanged() async throws {
        let fixture = try Fixture()
        try await TestApp.withApp(token: .researcher(groups: ["/Inference/admin"]), inferenceConnections: { app in
            try await fixture.configure(app)
        }) { app, token in
            let admin = try #require(token)
            let (revision, _) = try await fixture.setDefault(on: app)
            let input = try await Self.routeInput(on: app, token: admin)
            let grant = try #require(input.defaultGrant)
            let id = UUID()
            let sql = try #require(app.db as? any SQLDatabase)
            let auditCount = try await sql.raw("SELECT id FROM audit_events").all().count
            let fields = #""routeId":"registered","routeGeneration":"1","evidenceSHA256":"\#(Self.evidence)","label":"Study authoring""#
            let grantFields = #""groupId":"\#(Self.group)","defaultRevision":"\#(revision)","grantSequence":"\#(grant.grantSequence)""#
            let duplicateLabel = #"{\#(fields),"label":"Study authoring","defaultGrant":{\#(grantFields)}}"#
            let duplicateSequence = #"{\#(fields),"defaultGrant":{\#(grantFields),"grantSequence":"\#(grant.grantSequence)"}}"#
            for wire in [duplicateLabel, duplicateSequence] {
                let response = try await Self.putRaw(wire, id: id, on: app, token: admin)
                #expect(response.status == .badRequest)
                #expect(response.headers.first(name: "Cache-Control") == "no-store")
                try await Self.expectFirstUseRows(on: app, connections: 0, credentials: 0)
                #expect(try await sql.raw("SELECT id FROM audit_events").all().count == auditCount)
            }
            #expect(fixture.storeOpens.withLock { $0 } == 0 && fixture.provider.starts == 0)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires an independent PostgreSQL route writer"))
    func revokedTeamAdminCannotObserveRouteStateAfterWaiting() async throws {
        let fixture = try Fixture()
        try await TestApp.withApp(token: .researcher(groups: ["/Inference/admin"]), inferenceConnections: { app in
            try await fixture.configure(app)
        }) { app, token in
            let admin = try #require(token)
            let body = try await Self.routeInput(on: app, token: admin)
            let id = UUID()
            let request = try await app.db.transaction { held in
                let sql = try #require(held as? any SQLDatabase)
                try await sql.raw("""
                    SELECT pg_advisory_xact_lock(hashtext('trove-inference-route-registration'), hashtext('registered' COLLATE "C"))
                    """)
                    .run()
                let request = Task { try await Self.put(body, id: id, on: app, token: admin, expecting: .forbidden) }
                do {
                    try await Self.waitForRouteLock(on: sql)
                    fixture.teamAuthorityEnabled.withLock { $0 = false }
                    try await sql.raw("""
                        UPDATE inference_route_registrations SET generation = 2, route_revision = 'later' WHERE route_id = 'registered'
                        """)
                        .run()
                    return request
                } catch {
                    request.cancel()
                    throw error
                }
            }
            _ = try await request.value
            fixture.teamAuthorityEnabled.withLock { $0 = true }
            _ = try await Self.put(body, id: id, on: app, token: admin, expecting: .conflict)
            try await Self.expectFirstUseRows(on: app, connections: 0, credentials: 0)
            #expect(fixture.storeOpens.withLock { $0 } == 0 && fixture.provider.starts == 0)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires independent PostgreSQL transactions"))
    func concurrentExactRetriesCommitOneCreationAudit() async throws {
        let finalRefresh = FinalAuthorityRefresh()
        let fixture = try Fixture(finalRefresh: finalRefresh)
        try await TestApp.withApp(token: .researcher(groups: ["/Inference/admin"]), inferenceConnections: { app in
            try await fixture.configure(app)
        }) { app, token in
            let admin = try #require(token)
            let body = try await Self.routeInput(on: app, token: admin)
            let id = UUID()
            fixture.authorityCalls.withLock { $0 = 0 }
            async let first = finalRefresh.create(body, id: id, on: app, token: admin)
            defer { finalRefresh.release.continuation.finish() }
            var arrival = finalRefresh.reached.stream.makeAsyncIterator()
            try #require(await arrival.next() != nil)
            async let second = Self.put(body, id: id, on: app, token: admin)
            do {
                try await Self.waitForBlockedInsert(on: app)
            } catch {
                finalRefresh.release.continuation.finish()
                throw error
            }
            finalRefresh.release.continuation.finish()
            let receipts = try await (first, second)
            #expect(try Self.decode(Metadata.self, receipts.0) == Self.decode(Metadata.self, receipts.1))
            try await Self.expectFirstUseRows(on: app, connections: 1, credentials: 0)
        }
    }
}


extension InferenceConnectionFirstUseHTTPTests {
    private static func decode<Value: Decodable>(_ type: Value.Type, _ response: TestingHTTPResponse) throws -> Value {
        try JSONDecoder().decode(type, from: Data(buffer: response.body))
    }

    static func token(subject: String, groups: [String]) async throws -> String {
        let keys = JWTKeyCollection()
        await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
        return try await TestApp.signToken(keys: keys, subject: subject, roles: [], groups: groups)
    }

    private static func routeInput(on app: Application, token: String) async throws -> Input {
        let response = try await app.sendRequest(.GET, "\(groupPath)/inference-routes") { $0.bearerAuth(token) }
        try #require(response.status == .ok)
        let route = try #require(try decode([Components.Schemas.GroupInferenceRoute].self, response).first)
        return .init(
            routeId: route.routeId,
            label: "Study authoring",
            routeGeneration: route.routeGeneration,
            evidenceSHA256: route.evidenceSHA256,
            defaultGrant: route.defaultGrant
        )
    }

    private static func selection(_ id: UUID, on app: Application, token: String) async throws -> Components.Schemas.InferenceCredentialSelection {
        let response = try await app.sendRequest(.GET, "\(collection)/\(id)/credential-selection") { $0.bearerAuth(token) }
        try #require(response.status == .ok)
        return try decode(Components.Schemas.InferenceCredentialSelection.self, response)
    }

    private static func selectAssignment(_ shared: Shared.Fixture, id: UUID, on app: Application, token: String) async throws -> String {
        let state = try await selection(id, on: app, token: token)
        #expect(state.credentialSelectionId == nil && state.selectedAssignment == nil)
        #expect(state.choices == [.init(id: shared.assignment.uuidString, versionId: shared.version.uuidString, label: "Fixture credential")])
        let response = try await app.sendRequest(.PUT, "\(collection)/\(id)/credential-selection") { request in
            request.bearerAuth(token)
            try request.encodeJSONBody(Components.Schemas.InferenceCredentialSelectionInput(
                platformAssignmentId: shared.assignment.uuidString, platformVersionId: shared.version.uuidString
            ))
        }
        try #require(response.status == .ok)
        return try #require(try decode(Components.Schemas.InferenceCredentialSelectionEpoch.self, response).credentialSelectionId)
    }

    private static func put(
        _ body: Input, id: UUID, on app: Application, token: String?, expecting status: HTTPResponseStatus = .created
    ) async throws -> TestingHTTPResponse {
        let response = try await Self.firstUseRequest(id, input: body).send(on: app, token: token)
        try #require(response.status == status)
        #expect(response.headers.first(name: "Cache-Control") == "no-store")
        return response
    }

    private static func expectFirstUseRows(on app: Application, connections: Int, credentials: Int) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        #expect(try await sql.raw("SELECT id FROM inference_connections").all().count == connections)
        #expect(try await sql.raw("SELECT id FROM inference_credential_versions").all().count == credentials)
        #expect(try await sql.raw("SELECT id FROM inference_credential_commands").all().count == credentials)
        #expect(try await sql.raw("SELECT id FROM inference_connection_approvals").all().isEmpty)
        let audit = try await sql.raw("SELECT id FROM audit_events WHERE action = 'inference.connection.created'").all()
        #expect(audit.count == connections)
    }

    private static func expectForbiddenRequests(_ input: Input, id: UUID, on app: Application, fixture: Fixture) async throws {
        _ = try await put(input, id: id, on: app, token: nil, expecting: .unauthorized)
        for (subject, groups) in [
            ("reader", ["/Inference/researcher"]), ("outsider", ["/Other/admin"]), ("removed-admin", ["/Inference/admin"]),
            ("last-check", ["/Inference/admin"])
        ] {
            fixture.authorityCalls.withLock { $0 = 0 }
            let signed = try await token(subject: subject, groups: groups)
            _ = try await put(input, id: id, on: app, token: signed, expecting: .forbidden)
        }
    }

    private static func expectInvalidEnvelopes(_ id: UUID, on app: Application, token: String) async throws {
        let required = #""routeId":"registered","routeGeneration":"1","evidenceSHA256":"\#(evidence)","label":"Study authoring""#
        for (wire, status) in [
            ("{\(required),\"credential\":\"synthetic-fixture\"}", HTTPResponseStatus.badRequest),
            ("{\(required),\"defaultGrant\":null}", .badRequest),
            (String(repeating: " ", count: 4097), .payloadTooLarge)
        ] {
            let response = try await putRaw(wire, id: id, on: app, token: token)
            #expect(response.status == status)
            #expect(response.headers.first(name: "Cache-Control") == "no-store")
        }
    }

    private static func putRaw(_ wire: String, id: UUID, on app: Application, token: String) async throws -> TestingHTTPResponse {
        try await app.sendRequest(.PUT, "\(collection)/\(id)") { request in
            request.bearerAuth(token)
            request.headers.contentType = .json
            request.body = ByteBuffer(string: wire)
        }
    }

    private static func waitForRouteLock(on sql: any SQLDatabase) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let waiting = try await sql.raw("""
                SELECT 1 FROM pg_locks WHERE locktype = 'advisory' AND NOT granted
                    AND pg_backend_pid() = ANY(pg_blocking_pids(pid))
                """)
                .first()
            if waiting != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(Bool(false), "Expected first use to wait for the route registration")
    }

    private static func waitForBlockedInsert(on app: Application) async throws {
        let (sql, databaseName) = try TestDatabase.postgresObserver(for: app)
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let waiting = try await sql.raw("""
                SELECT 1 FROM pg_locks AS waiting
                JOIN pg_stat_activity AS retry ON retry.pid = waiting.pid
                JOIN pg_stat_activity AS original ON original.pid = ANY(pg_blocking_pids(retry.pid))
                WHERE retry.datname = \(bind: databaseName) AND original.datname = retry.datname
                    AND NOT waiting.granted AND waiting.locktype = 'transactionid'
                    AND waiting.transactionid = original.backend_xid
                    AND original.state = 'idle in transaction' AND original.query LIKE 'INSERT INTO audit_events (%'
                    AND retry.query LIKE 'INSERT INTO inference_connections (%'
                """)
                .first()
            if waiting != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(Bool(false), "Expected the retry insert to wait on the original transaction before final authority refresh")
    }
}
