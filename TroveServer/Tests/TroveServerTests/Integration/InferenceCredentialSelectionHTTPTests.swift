// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import JWTKit
import PostgresNIO
import SQLKit
import Synchronization
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


struct InferenceCredentialSelectionHTTPTests {
    private typealias Shared = IntegrationCredentialRepositoryTests
    private typealias Input = Components.Schemas.InferenceCredentialSelectionInput
    private typealias State = Components.Schemas.InferenceCredentialSelection
    private typealias Epoch = Components.Schemas.InferenceCredentialSelectionEpoch

    private static let group = InferenceConnectionServiceTests.Fixture.teamID
    private static let otherGroup = UUID()
    private static let collection = "\(apiBasePath)/groups/\(group)/inference-connections"
    private static let reviewed = InferenceConnectionService.ReviewedCredentialRoute(
        id: "registered", generation: 1, evidenceSHA256: String(repeating: "a", count: 64)
    )

    @Test
    func inferenceUUIDsRequireTheWholeASCIIWireIdentity() throws {
        let canonical = "A1B2C3D4-FFFF-4000-8000-ABCDEF123456"
        let expected = try #require(UUID(uuidString: canonical))
        #expect(try Controller.inferenceID(canonical) == expected)
        #expect(try Controller.inferenceID(canonical.lowercased()) == expected)
        #expect(try Controller.inferenceID("A1b2C3d4-FfFf-4000-8000-aBcDeF123456") == expected)
        for malformed in [canonical + "\u{0}suffix", canonical + "\u{0}", " " + canonical, "Ａ" + canonical.dropFirst()] {
            #expect {
                try Controller.inferenceID(malformed)
            } throws: { ($0 as? ServerError)?.status == .badRequest }
        }
    }

    @Test
    func teamAdminDiscoversAndSelectsOnlyAnExactGrantedVersion() async throws {
        let provider = InferenceConnectionServiceTests.Fixture(revokeOnSecondSend: false)
        let shared = Shared.Fixture(target: try Self.reviewed.target())
        let otherAssignment = UUID()
        try await TestApp.withApp(token: .researcher(groups: ["/Inference/admin"]), inferenceConnections: { app in
            try await GroupFixtures.createGroup(on: app.db, id: Self.group, name: "Inference")
            try await GroupFixtures.createGroup(on: app.db, id: Self.otherGroup, name: "Other")
            let configured = try await InferenceConnectionServiceTests.service(provider, database: app.db) { _ in
                Issue.record("Discovery and selection must never open the platform vault")
                throw InferenceConnectionService.Failure.unavailable
            }
            let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
            try await app.db.transaction {
                try await Shared.seed(shared, group: Self.group, on: $0)
                try await IntegrationCredentialRepository.assignPlatformCredential(
                    shared.grant(group: Self.otherGroup, id: otherAssignment),
                    target: shared.target,
                    on: $0,
                    refreshAuthority: { Shared.platformActor }
                )
            }
            let authorization = AuthorizationService(grantorAuthority: .init { actor in
                let authority = provider.fetch(actor)
                guard actor.subject == "removed-admin" else {
                    return authority
                }
                return .init(issuer: actor.issuer, subject: actor.subject, enabled: false, roles: [], groups: [])
            })
            return .init(
                service: .init(database: app.db, authorization: authorization, routes: configured.routes),
                authentication: authentication
            )
        }) { app, token in
            let admin = try #require(token)
            let id = try await Self.createConnection(on: app, token: admin)
            let path = "\(Self.collection)/\(id)/credential-selection"
            try await Self.verifyAuthorizationAndEnvelope(on: app, path: path, admin: admin)

            let initial = try await Self.discover(on: app, path: path, token: admin)
            #expect(initial.supportsTeamOwnedCredential)
            #expect(initial.credentialSelectionId == nil && initial.selectedAssignment == nil)
            #expect(initial.choices == [.init(id: shared.assignment.uuidString, versionId: shared.version.uuidString, label: "Fixture credential")])
            let page = try await Self.discover(on: app, path: "\(path)?afterId=\(shared.assignment)&limit=1", token: admin)
            #expect(page.choices.isEmpty)

            let outsideTeam = Input(platformAssignmentId: otherAssignment.uuidString, platformVersionId: shared.version.uuidString)
            _ = try await Self.put(outsideTeam, on: app, path: path, token: admin, status: .serviceUnavailable)
            let unknownVersion = Input(platformAssignmentId: shared.assignment.uuidString, platformVersionId: UUID().uuidString)
            _ = try await Self.put(unknownVersion, on: app, path: path, token: admin, status: .serviceUnavailable)
            #expect(try await Self.discover(on: app, path: path, token: admin) == initial)

            try await Self.verifyEpochAndRevocation(on: app, path: path, admin: admin, shared: shared)
            #expect(provider.starts == 1)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires independent PostgreSQL custody locks"), arguments: [false, true])
    func discoverySerializesWithCustodyRevocation(pinOnly: Bool) async throws {
        let shared = Shared.Fixture(target: try Self.reviewed.target())
        let provider = InferenceConnectionServiceTests.Fixture(revokeOnSecondSend: false)
        let refresh = FinalAuthorityRefresh()
        try await TestApp.withApp(token: .researcher(groups: ["/Inference/admin"]), inferenceConnections: { app in
            try await GroupFixtures.createGroup(on: app.db, id: Self.group, name: "Inference")
            let configured = try await InferenceConnectionServiceTests.service(provider, database: app.db) { _ in
                throw InferenceConnectionService.Failure.unavailable
            }
            try await app.db.transaction { try await Shared.seed(shared, group: Self.group, on: $0) }
            let authorization = AuthorizationService(grantorAuthority: .init { actor in
                await refresh.pauseOnSecondFetch()
                return provider.fetch(actor)
            })
            let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
            return .init(service: .init(database: app.db, authorization: authorization, routes: configured.routes), authentication: authentication)
        }) { app, token in
            let admin = try #require(token)
            let id = try await Self.createConnection(on: app, token: admin)
            let path = "\(Self.collection)/\(id)/credential-selection"
            var epoch: String?
            if pinOnly {
                let assigned = Input(platformAssignmentId: shared.assignment.uuidString, platformVersionId: shared.version.uuidString)
                let response = try await Self.put(assigned, on: app, path: path, token: admin)
                let selected = try JSONDecoder().decode(Epoch.self, from: Data(buffer: response.body))
                let selectedEpoch: String = try #require(selected.credentialSelectionId)
                epoch = selectedEpoch
            }
            let page = pinOnly ? "\(path)?afterId=\(shared.assignment)&limit=1" : "\(path)?limit=1"
            let current = try await Self.verifyCustodyLockedDuringRefresh(shared, refresh: refresh, on: app, page: page, admin: admin)
            let choice = Components.Schemas.GroupInferenceCredentialAssignment(
                id: shared.assignment.uuidString, versionId: shared.version.uuidString, label: "Fixture credential"
            )
            #expect(current.selectedAssignment == (pinOnly ? choice : nil))
            #expect(current.choices == (pinOnly ? [] : [choice]))

            let revoked = try await Self.discoverAfterWaitingForRevocation(shared, on: app, page: page, admin: admin)
            #expect(revoked.credentialSelectionId == epoch)
            #expect(revoked.selectedAssignment == nil && revoked.choices.isEmpty)
        }
    }
}


extension InferenceCredentialSelectionHTTPTests {
    private struct StoredAuditID: Decodable, Equatable {
        let id: UUID
    }

    private static func createConnection(on app: Application, token: String) async throws -> String {
        let created = try await app.sendRequest(.POST, collection) { request in
            request.bearerAuth(token)
            request.headers.add(name: "Idempotency-Key", value: UUID().uuidString)
            try request.encodeJSONBody(Components.Schemas.InferenceConnectionCreateInput(
                routeId: reviewed.id, label: "Existing connection", credential: "synthetic-fixture", requestedPurpose: .questionnaireAuthoring
            ))
        }
        try #require(created.status == .created)
        return try JSONDecoder().decode(Components.Schemas.InferenceConnectionMetadata.self, from: Data(buffer: created.body)).connectionId
    }

    static func authRequests(path: String = "\(collection)/\(dummyUUID)/credential-selection") -> [AuthRouteRequest] {
        [.init(.GET, path), .init(.PUT, path, body: Input())]
    }

    private static func verifyAuthorizationAndEnvelope(on app: Application, path: String, admin: String) async throws {
        let requests = authRequests(path: path)
        for request in requests {
            try await request.expectStatus(.unauthorized, on: app, token: nil, noStore: true)
        }
        let keys = JWTKeyCollection()
        await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
        for (subject, memberships) in [
            ("reader", ["/Inference/researcher"]), ("outsider", ["/Other/admin"]), ("removed-admin", ["/Inference/admin"])
        ] {
            let token = try await TestApp.signToken(keys: keys, subject: subject, roles: [TestApp.researcherRole], groups: memberships)
            for request in requests {
                try await request.expectStatus(.forbidden, on: app, token: token, noStore: true)
            }
        }
        _ = try await put(.init(platformAssignmentId: UUID().uuidString), on: app, path: path, token: admin, status: .badRequest)
        let invalidAssignment = Input(
            platformAssignmentId: UUID().uuidString + "\u{0}suffix", platformVersionId: UUID().uuidString
        )
        _ = try await put(invalidAssignment, on: app, path: path, token: admin, status: .badRequest)
        let oversized = try await app.sendRequest(.PUT, path) { request in
            request.bearerAuth(admin)
            request.headers.contentType = .json
            request.body = ByteBuffer(string: String(repeating: " ", count: 4097))
        }
        #expect(oversized.status == .payloadTooLarge)
        #expect(oversized.headers.first(name: "Cache-Control") == "no-store")
    }

    private static func verifyEpochAndRevocation(on app: Application, path: String, admin: String, shared: Shared.Fixture) async throws {
        let assigned = Input(platformAssignmentId: shared.assignment.uuidString, platformVersionId: shared.version.uuidString)
        let assignedResponse = try await put(assigned, on: app, path: path, token: admin)
        let selected = try JSONDecoder().decode(Epoch.self, from: Data(buffer: assignedResponse.body))
        let epoch = try #require(selected.credentialSelectionId)
        let current = try await discover(on: app, path: path, token: admin)
        #expect(current.credentialSelectionId == epoch && current.selectedAssignment == current.choices.first)
        try await verifyExplicitNullRejected(on: app, path: path, admin: admin, state: current, epoch: epoch)
        _ = try await put(.init(), on: app, path: path, token: admin, status: .conflict)

        try await app.db.transaction {
            try await IntegrationCredentialRepository.revokePlatformAssignment(
                shared.grant(group: group), target: shared.target, on: $0, refreshAuthority: { Shared.platformActor }
            )
        }
        let revoked = try await discover(on: app, path: path, token: admin)
        #expect(revoked.choices.isEmpty && revoked.selectedAssignment == nil && revoked.credentialSelectionId == epoch)
        let revokedInput = Input(
            expectedSelectionId: epoch, platformAssignmentId: shared.assignment.uuidString, platformVersionId: shared.version.uuidString
        )
        _ = try await put(revokedInput, on: app, path: path, token: admin, status: .serviceUnavailable)

        let response = try await put(.init(expectedSelectionId: epoch), on: app, path: path, token: admin)
        let restored = try JSONDecoder().decode(Epoch.self, from: Data(buffer: response.body))
        #expect(restored.credentialSelectionId != nil && restored.credentialSelectionId != epoch)
        let sql = try #require(app.db as? any SQLDatabase)
        let audit = try await sql.raw("""
            SELECT id FROM audit_events WHERE group_id = \(bind: group) AND action = 'inference.credential.selection.changed'
            """)
            .all()
        #expect(audit.count == 2)
    }

    private static func verifyExplicitNullRejected(
        on app: Application, path: String, admin: String, state: State, epoch: String
    ) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let audits: SQLQueryString = "SELECT id FROM audit_events ORDER BY id"
        let before = try await sql.raw(audits).all(decoding: StoredAuditID.self)
        for body in [
            #"{"expectedSelectionId":null}"#,
            #"{"expectedSelectionId":"\#(epoch)","platformAssignmentId":null}"#,
            #"{"expectedSelectionId":"\#(epoch)","platformVersionId":null}"#,
            #"{"expectedSelectionId":"\#(epoch)","platformAssignmentId":null,"platformVersionId":null}"#
        ] {
            let response = try await app.sendRequest(.PUT, path) { request in
                request.bearerAuth(admin)
                request.headers.contentType = .json
                request.body = ByteBuffer(string: body)
            }
            #expect(response.status == .badRequest)
            #expect(response.headers.first(name: "Cache-Control") == "no-store")
            #expect(try await discover(on: app, path: path, token: admin) == state)
            #expect(try await sql.raw(audits).all(decoding: StoredAuditID.self) == before)
        }
    }

    private static func discover(on app: Application, path: String, token: String) async throws -> State {
        let response = try await app.sendRequest(.GET, path) { $0.bearerAuth(token) }
        try #require(response.status == .ok)
        #expect(response.headers.first(name: "Cache-Control") == "no-store")
        let json = Data(buffer: response.body)
        let object = try #require(try JSONSerialization.jsonObject(with: json) as? [String: Any])
        #expect(Set(object.keys).isSubset(of: ["supportsTeamOwnedCredential", "credentialSelectionId", "selectedAssignment", "choices"]))
        let assignments = (object["choices"] as? [[String: Any]] ?? []) + [object["selectedAssignment"] as? [String: Any]].compactMap { $0 }
        for assignment in assignments {
            #expect(Set(assignment.keys) == ["id", "versionId", "label"])
        }
        return try JSONDecoder().decode(State.self, from: json)
    }

    private static func put(
        _ value: Input, on app: Application, path: String, token: String, status: HTTPResponseStatus = .ok
    ) async throws -> TestingHTTPResponse {
        let response = try await app.sendRequest(.PUT, path) { request in
            request.bearerAuth(token)
            try request.encodeJSONBody(value)
        }
        try #require(response.status == status)
        #expect(response.headers.first(name: "Cache-Control") == "no-store")
        return response
    }
}


extension InferenceCredentialSelectionHTTPTests {
    private final class FinalAuthorityRefresh: Sendable {
        let reached = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let calls = Mutex<Int?>(nil)

        func pauseOnSecondFetch() async {
            let shouldPause = calls.withLock { count in
                guard let previous = count else {
                    return false
                }
                count = previous + 1
                return previous == 1
            }
            if shouldPause {
                var iterator = release.stream.makeAsyncIterator()
                reached.continuation.yield(())
                _ = await iterator.next()
            }
        }

        func discover(on app: Application, path: String, token: String) async throws -> State {
            defer { reached.continuation.finish() }
            return try await InferenceCredentialSelectionHTTPTests.discover(on: app, path: path, token: token)
        }
    }

    private static func verifyCustodyLockedDuringRefresh(
        _ shared: Shared.Fixture, refresh: FinalAuthorityRefresh, on app: Application, page: String, admin: String
    ) async throws -> State {
        refresh.calls.withLock { $0 = 0 }
        async let reading = refresh.discover(on: app, path: page, token: admin)
        defer { refresh.release.continuation.finish() }
        var arrival = refresh.reached.stream.makeAsyncIterator()
        try #require(await arrival.next() != nil)
        await #expect {
            try await app.db.transaction { held in
                let sql = try #require(held as? any SQLDatabase)
                try await sql.raw("SET LOCAL lock_timeout = '500ms'").run()
                try await Self.revoke(shared, on: held)
            }
        } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "55P03" }
        refresh.release.continuation.finish()
        return try await reading
    }

    private static func discoverAfterWaitingForRevocation(
        _ shared: Shared.Fixture, on app: Application, page: String, admin: String
    ) async throws -> State {
        let reading = try await app.db.transaction { held in
            let sql = try await IntegrationCredentialRepository.lockPlatformCredential(shared.credential, target: shared.target, on: held)
            let reading = Task { try await Self.discover(on: app, path: page, token: admin) }
            do {
                try await Self.waitForDiscoveryLock(on: sql)
                try await Self.revoke(shared, on: held)
                return reading
            } catch {
                reading.cancel()
                throw error
            }
        }
        return try await reading.value
    }

    private static func waitForDiscoveryLock(on sql: any SQLDatabase) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let blocked = try await sql.raw("""
                SELECT 1 FROM pg_locks WHERE NOT granted AND pg_backend_pid() = ANY(pg_blocking_pids(pid))
                """)
                .first()
            if blocked != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(Bool(false), "Expected discovery to wait for the custody row")
    }

    private static func revoke(_ shared: Shared.Fixture, on transaction: any Database) async throws {
        try await IntegrationCredentialRepository.revokePlatformAssignment(
            shared.grant(group: group), target: shared.target, on: transaction, refreshAuthority: { Shared.platformActor }
        )
    }
}
