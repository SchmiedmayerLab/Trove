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


struct PlatformInferenceCredentialHTTPTests {
    final class ProviderWrites: Sendable {
        let count = Mutex(0)
    }

    private struct Envelope {
        let method: HTTPMethod
        let path: String
        let capacity: Int

        init(_ method: HTTPMethod, _ path: String, _ capacity: Int) {
            self.method = method
            self.path = path
            self.capacity = capacity
        }
    }

    struct Paths: Sendable {
        let credentialID = UUID()
        let version = UUID().uuidString
        let assignment = UUID()

        var credential: String { collection + "/" + credentialID.uuidString }
        var versionPath: String { credential + "/versions/" + version }
        var assignments: String { credential + "/assignments" }
        var assignmentPath: String { assignments + "/" + assignment.uuidString }
    }

    private static let role = "platform-inference-fixture"
    static let route = Components.Schemas.InferenceCredentialRoute(
        routeId: "platform-custody-fixture", routeGeneration: "1", evidenceSHA256: String(repeating: "d", count: 64)
    )
    private static let collection = "\(apiBasePath)/platform/inference/credentials"

    private static let marker = "synthetic-envelope-marker"

    private static func fixtureEncryption() throws -> CredentialEncryption {
        try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(data: Data(repeating: 0x42, count: 32))])
    }

    static func withRuntime(
        hasPlatformVault: Bool = true,
        operatorEnabled: @escaping @Sendable () -> Bool = { true },
        _ test: @escaping @Sendable (Application, String, String, String, ProviderWrites) async throws -> Void
    ) async throws {
        let sends = ProviderWrites()
        let encryption = try fixtureEncryption()
        let resource = try ManagedCredentialVault.Resource(projectNumber: 1, secretID: "synthetic-platform")
        let vault = ManagedCredentialVault(resource: resource, encryption: encryption) { method, url, _ in
            #expect(method == .post)
            #expect(url.absoluteString == "https://secretmanager.googleapis.com/v1/projects/1/secrets/synthetic-platform:addVersion")
            return {
                let version = sends.count.withLock { count in
                    count += 1
                    return count
                }
                return .init(response: {
                    Data(#"{"name":"projects/1/secrets/synthetic-platform/versions/\#(version)","state":"ENABLED"}"#.utf8)
                }, cancel: {})
            }
        }
        try await TestApp.withApp(inferenceConnections: { app in
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("""
                INSERT INTO inference_route_registrations (route_id, generation, route_revision, evidence_sha256, upstream_allowance_id)
                VALUES (\(bind: route.routeId), 1, 'reviewed', \(bind: route.evidenceSHA256), 'synthetic-allowance')
                """)
                .run()
            let makeVault: InferenceConnectionService.Route.PlatformCredentialVault = { _ in vault }
            let registration = InferenceConnectionService.Route(
                generation: 1, revision: "reviewed", evidenceSHA256: route.evidenceSHA256, platformCredentialVault: hasPlatformVault ? makeVault : nil
            ) { _, _ in
                Issue.record("Platform administration reached the team credential store")
                throw InferenceConnectionService.Failure.unavailable
            }
            let authorization = AuthorizationService(platformAuthority: .init { actor in
                let roles = actor.subject == "operator" ? [role] : []
                return .init(issuer: actor.issuer, subject: actor.subject, enabled: operatorEnabled(), roles: roles, groups: [])
            })
            let service = InferenceConnectionService(
                database: app.db,
                authorization: authorization,
                routes: [Data(route.routeId.utf8): registration],
                platformCredentialRole: role
            )
            return .init(service: service, authentication: encryption, platformAdminRole: role)
        }) { app, researcherToken in
            let keys = JWTKeyCollection()
            await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
            let token = try await TestApp.signToken(keys: keys, subject: "operator", roles: [role], groups: [])
            let stale = try await TestApp.signToken(keys: keys, subject: "removed-operator", roles: [role], groups: [])
            try await test(app, token, stale, #require(researcherToken), sends)
        }
    }

    static func put<Value: Encodable & Sendable>(
        _ value: Value, path: String, token: String, on app: Application, expecting: HTTPResponseStatus = .noContent
    ) async throws {
        let response = try await app.sendRequest(.PUT, path) { request in
            request.bearerAuth(token)
            try request.encodeJSONBody(value)
        }
        try #require(response.status == expecting)
        #expect(response.headers.first(name: "Cache-Control") == "no-store")
        #expect(!String(decoding: response.body.readableBytesView, as: UTF8.self).contains(marker))
    }

    private static func verifyRotation(
        _ app: Application, token: String, stale: String, researcher: String, paths: Paths
    ) async throws {
        let wrongRoute = Components.Schemas.InferenceCredentialRoute(
            routeId: Self.route.routeId, routeGeneration: "0", evidenceSHA256: Self.route.evidenceSHA256
        )
        let invalid = Components.Schemas.PlatformInferenceCredentialRotationInput(route: wrongRoute, credential: Self.marker + " ")
        try await Self.put(invalid, path: paths.versionPath, token: stale, on: app, expecting: .forbidden)
        try await Self.put(invalid, path: paths.versionPath, token: researcher, on: app, expecting: .forbidden)
        try await Self.put(
            Components.Schemas.PlatformInferenceCredentialRegistrationInput(route: Self.route, label: "Shared fixture"),
            path: paths.credential,
            token: token,
            on: app
        )
        let staleRoute = Components.Schemas.InferenceCredentialRoute(
            routeId: Self.route.routeId, routeGeneration: "2", evidenceSHA256: Self.route.evidenceSHA256
        )
        let staleRotation = Components.Schemas.PlatformInferenceCredentialRotationInput(route: staleRoute, credential: Self.marker)
        try await Self.put(staleRotation, path: paths.versionPath, token: token, on: app, expecting: .conflict)
        let invalidCredential = Components.Schemas.PlatformInferenceCredentialRotationInput(route: Self.route, credential: Self.marker + " ")
        try await Self.put(invalidCredential, path: paths.versionPath, token: token, on: app, expecting: .badRequest)
        try await Self.put(
            Components.Schemas.PlatformInferenceCredentialRotationInput(route: Self.route, credential: Self.marker),
            path: paths.versionPath,
            token: token,
            on: app
        )
        try await Self.put(
            Components.Schemas.PlatformInferenceCredentialActivationInput(route: Self.route),
            path: paths.versionPath + "/activation",
            token: token,
            on: app
        )
    }

    private static func verifyInventory(
        _ app: Application, token: String, paths: Paths, group: UUID
    ) async throws {
        let assigned = try await app.sendRequest(.GET, paths.assignments) { $0.bearerAuth(token) }
        try #require(assigned.status == .ok)
        #expect(assigned.headers.first(name: "Cache-Control") == "no-store")
        let rows = try JSONDecoder().decode(
            [Components.Schemas.PlatformInferenceCredentialAssignmentMetadata].self, from: Data(buffer: assigned.body)
        )
        #expect(rows == [.init(id: paths.assignment.uuidString, groupId: group.uuidString)])

        let inventory = try await app.sendRequest(.GET, Self.collection) { $0.bearerAuth(token) }
        try #require(inventory.status == .ok)
        #expect(inventory.headers.first(name: "Cache-Control") == "no-store")
        let records = try JSONDecoder().decode(
            [Components.Schemas.PlatformInferenceCredentialMetadata].self, from: Data(buffer: inventory.body)
        )
        #expect(records.map(\.activeVersionId) == [paths.version])
        #expect(records.map(\.route) == [Self.route])
        let metadata = String(decoding: inventory.body.readableBytesView, as: UTF8.self)
        #expect(!metadata.contains(Self.marker) && !metadata.contains("projects/"))
    }

    @Test
    func administrationBindsTheReviewedRouteAndUsesOneWriteForRotationAndActivation() async throws {
        try await Self.withRuntime { app, token, stale, researcher, sends in
            let group = try await GroupFixtures.createGroup(on: app.db, name: "Custody fixture team").requireId()
            let paths = Paths()
            for request in Self.authRequests(paths: paths, group: group) {
                try await request.expectStatus(.unauthorized, on: app, token: nil, noStore: true)
                try await request.expectStatus(.forbidden, on: app, token: researcher, noStore: true)
                try await request.expectStatus(.forbidden, on: app, token: stale, noStore: true)
            }
            #expect(sends.count.withLock { $0 } == 0)
            try await Self.verifyRotation(app, token: token, stale: stale, researcher: researcher, paths: paths)
            #expect(sends.count.withLock { $0 } == 1)
            let grant = Components.Schemas.PlatformInferenceCredentialAssignmentInput(route: Self.route, groupId: group.uuidString, active: true)
            try await Self.put(grant, path: paths.assignmentPath, token: token, on: app)
            try await Self.verifyInventory(app, token: token, paths: paths, group: group)

            try await Self.put(
                Components.Schemas.PlatformInferenceCredentialRevocationInput(route: Self.route, expectedPendingVersionId: paths.version),
                path: paths.credential + "/revocation",
                token: token,
                on: app,
                expecting: .conflict
            )
            let withdrawal = Components.Schemas.PlatformInferenceCredentialAssignmentInput(
                route: Self.route, groupId: group.uuidString, active: false
            )
            try await Self.put(withdrawal, path: paths.assignmentPath, token: token, on: app)
            try await Self.put(
                Components.Schemas.PlatformInferenceCredentialRevocationInput(route: Self.route, expectedActiveVersionId: paths.version),
                path: paths.credential + "/revocation",
                token: token,
                on: app
            )
            #expect(sends.count.withLock { $0 } == 1)
        }
    }

    @Test
    func registrationRequiresAPlatformVaultBeforeWritingTheCredentialOrAudit() async throws {
        try await Self.withRuntime(hasPlatformVault: false) { app, token, _, _, sends in
            let paths = Paths()
            try await Self.put(
                Components.Schemas.PlatformInferenceCredentialRegistrationInput(route: Self.route, label: "Shared fixture"),
                path: paths.credential,
                token: token,
                on: app,
                expecting: .conflict
            )
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT id FROM integration_credentials WHERE id = \(bind: paths.credentialID)").all().isEmpty)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE target_id = \(bind: paths.credentialID)").all().isEmpty)
            #expect(sends.count.withLock { $0 } == 0)
        }
    }

    @Test
    func everyPlatformOperationBoundsTheEnvelopeAndRedactsFailures() async throws {
        try await Self.withRuntime { app, token, _, _, sends in
            let credential = Self.collection + "/" + UUID().uuidString
            let version = credential + "/versions/" + UUID().uuidString
            let assignments = credential + "/assignments"
            let envelopes: [Envelope] = [
                .init(.GET, Self.collection, 0),
                .init(.GET, assignments, 0),
                .init(.PUT, credential, 4096),
                .init(.PUT, version, 32 * 1024),
                .init(.PUT, version + "/activation", 4096),
                .init(.PUT, credential + "/revocation", 4096),
                .init(.PUT, assignments + "/" + UUID().uuidString, 4096)
            ]
            for envelope in envelopes {
                let response = try await app.sendRequest(envelope.method, envelope.path) { request in
                    request.bearerAuth(token)
                    try request.encodeJSONBody(["credential": Self.marker + String(repeating: "X", count: envelope.capacity)])
                }
                #expect(response.status.code == 413)
                #expect(response.headers.first(name: "Cache-Control") == "no-store")
                #expect(!String(decoding: response.body.readableBytesView, as: UTF8.self).contains(Self.marker))
            }

            let denied = try await app.sendRequest(.GET, Self.collection)
            #expect(denied.status == .unauthorized)
            #expect(denied.headers.first(name: "Cache-Control") == "no-store")
            #expect(sends.count.withLock { $0 } == 0)
        }
    }
}


extension PlatformInferenceCredentialHTTPTests {
    static func authRequests(paths: Paths = .init(), group: UUID = dummyUUID) -> [AuthRouteRequest] {
        let registration = Components.Schemas.PlatformInferenceCredentialRegistrationInput(route: route, label: "Shared fixture")
        return [
            .init(.GET, collection),
            .init(.GET, paths.assignments),
            .init(.PUT, paths.credential, body: registration),
            .init(.PUT, paths.versionPath, body: Components.Schemas.PlatformInferenceCredentialRotationInput(route: route, credential: marker)),
            .init(.PUT, paths.versionPath + "/activation", body: Components.Schemas.PlatformInferenceCredentialActivationInput(route: route)),
            .init(.PUT, paths.credential + "/revocation", body: Components.Schemas.PlatformInferenceCredentialRevocationInput(
                route: route, expectedActiveVersionId: paths.version
            )),
            .init(.PUT, paths.assignmentPath, body: Components.Schemas.PlatformInferenceCredentialAssignmentInput(
                route: route, groupId: group.uuidString, active: true
            ))
        ]
    }

    private static func verifyReplacementReceipts(_ app: Application, prior: String, replacement: String) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let current = try #require(UUID(uuidString: prior))
        let next = try #require(UUID(uuidString: replacement))
        let result = try await sql.raw("""
            SELECT original.state AS original_state, replacement.state AS replacement_state,
                original.activation_audit_id AS original_activation, original.retirement_audit_id AS original_retirement,
                replacement.activation_audit_id AS replacement_activation
            FROM integration_credential_versions AS original
            JOIN integration_credential_versions AS replacement ON replacement.credential_id = original.credential_id
            WHERE original.id = \(bind: current) AND replacement.id = \(bind: next)
            """)
            .first()
        let row = try #require(result)
        #expect(try row.decode(column: "original_state", as: String.self) == "retired")
        #expect(try row.decode(column: "replacement_state", as: String.self) == "active")
        let originalActivation = try row.decode(column: "original_activation", as: UUID.self)
        let replacementActivation = try row.decode(column: "replacement_activation", as: UUID.self)
        #expect(try row.decode(column: "original_retirement", as: UUID.self) == replacementActivation)
        #expect(originalActivation != replacementActivation)
    }

    private static func verifyActivationReplays(_ app: Application, token: String, paths: Paths, replacementPath: String) async throws {
        for (path, predecessor) in [(paths.versionPath, nil as String?), (replacementPath, paths.version)] {
            let exact = Components.Schemas.PlatformInferenceCredentialActivationInput(route: Self.route, expectedVersionId: predecessor)
            try await Self.put(exact, path: path + "/activation", token: token, on: app)
            try await Self.put(
                Components.Schemas.PlatformInferenceCredentialActivationInput(
                    route: Self.route, expectedVersionId: predecessor == nil ? UUID().uuidString : nil
                ),
                path: path + "/activation",
                token: token,
                on: app,
                expecting: .conflict
            )
            try await Self.put(
                Components.Schemas.PlatformInferenceCredentialRotationInput(
                    route: Self.route, expectedVersionId: predecessor, credential: Self.marker
                ),
                path: path,
                token: token,
                on: app
            )
        }
    }

    @Test
    func replacementUsesOneReceiptToRetireThePriorVersionAndActivateTheNext() async throws {
        try await Self.withRuntime { app, token, stale, researcher, sends in
            let paths = Paths()
            try await Self.verifyRotation(app, token: token, stale: stale, researcher: researcher, paths: paths)
            let replacement = UUID().uuidString
            let replacementPath = paths.credential + "/versions/" + replacement
            try await Self.put(
                Components.Schemas.PlatformInferenceCredentialRotationInput(
                    route: Self.route, expectedVersionId: paths.version, credential: Self.marker
                ),
                path: replacementPath,
                token: token,
                on: app
            )
            try await Self.put(
                Components.Schemas.PlatformInferenceCredentialActivationInput(route: Self.route),
                path: paths.versionPath + "/activation",
                token: token,
                on: app
            )
            try await Self.put(
                Components.Schemas.PlatformInferenceCredentialActivationInput(route: Self.route, expectedVersionId: paths.version),
                path: replacementPath + "/activation",
                token: token,
                on: app
            )
            try await Self.verifyActivationReplays(app, token: token, paths: paths, replacementPath: replacementPath)
            try await Self.verifyReplacementReceipts(app, prior: paths.version, replacement: replacement)
            let sql = try #require(app.db as? any SQLDatabase)
            let audits = try await Self.credentialAuditVersions(.platformIntegrationCredentialActivated, paths: paths, on: sql)
            #expect(audits.sorted() == [paths.version.lowercased(), replacement.lowercased()].sorted())
            #expect(sends.count.withLock { $0 } == 2)
        }
    }
}

extension PlatformInferenceCredentialHTTPTests {
    private static func insertPendingVersion(_ pending: UUID, paths: Paths, on sql: any SQLDatabase) async throws {
        let previous = try #require(UUID(uuidString: paths.version))
        let binding = PlatformCredentialRotation.Binding(
            credentialID: paths.credentialID,
            versionID: pending,
            target: .init(
                adapter: "inference",
                target: route.routeId,
                revision: "\(route.routeGeneration):\(route.evidenceSHA256)",
                operation: "questionnaire-authoring"
            )
        )
        let resource = "projects/1/secrets/synthetic-platform"
        let bytes = Data((marker + "-pending").utf8)
        let replay = try binding.requestBinding(resource: resource, expectedVersionID: previous)
        let tag = try fixtureEncryption().tagRequest(credential: bytes, binding: replay)
        try await sql.raw("""
            INSERT INTO integration_credential_versions (id, credential_id, secret_resource, state, key_id, credential_mac)
            VALUES (\(bind: pending), \(bind: paths.credentialID), \(bind: resource), 'dispatching', \(bind: tag.keyID), \(bind: tag.code))
            """)
            .run()
    }

    private static func credentialAuditVersions(
        _ action: AuditEvent.Action, paths: Paths, on sql: any SQLDatabase
    ) async throws -> [String] {
        try await sql.raw("""
            SELECT target_version FROM audit_events WHERE action = \(bind: action.rawValue) AND target_id = \(bind: paths.credentialID)
            """)
            .all()
            .map { try $0.decode(column: "target_version", as: String.self) }
    }

    @Test
    func completedRotationReplaysExactlyAndConflictsOnChangedContent() async throws {
        try await Self.withRuntime { app, token, stale, researcher, sends in
            let paths = Paths()
            try await Self.verifyRotation(app, token: token, stale: stale, researcher: researcher, paths: paths)
            let request = Components.Schemas.PlatformInferenceCredentialRotationInput(route: Self.route, credential: Self.marker)
            try await Self.put(request, path: paths.versionPath, token: token, on: app)
            try await Self.put(request, path: paths.versionPath, token: stale, on: app, expecting: .forbidden)
            var changed = request
            changed.credential += "-different"
            try await Self.put(changed, path: paths.versionPath, token: token, on: app, expecting: .conflict)
            changed = request
            changed.expectedVersionId = UUID().uuidString
            try await Self.put(changed, path: paths.versionPath, token: token, on: app, expecting: .conflict)

            let sql = try #require(app.db as? any SQLDatabase)
            #expect(sends.count.withLock { $0 } == 1)
            let audits = try await Self.credentialAuditVersions(.platformIntegrationCredentialActivated, paths: paths, on: sql)
            #expect(audits == [paths.version.lowercased()])
        }
    }

    @Test
    func platformInferenceStorageRequiresAnImmutableReplayDigestPair() async throws {
        try await Self.withRuntime { app, token, _, _, sends in
            let paths = Paths()
            try await Self.put(
                Components.Schemas.PlatformInferenceCredentialRegistrationInput(route: Self.route, label: "Shared fixture"),
                path: paths.credential,
                token: token,
                on: app
            )
            let pending = UUID()
            let sql = try #require(app.db as? any SQLDatabase)
            for keyID: String? in [nil, "fixture"] {
                await #expect(throws: (any Error).self) {
                    try await sql.raw("""
                        INSERT INTO integration_credential_versions (id, credential_id, secret_resource, state, key_id)
                        VALUES (\(bind: pending), \(bind: paths.credentialID), 'projects/1/secrets/synthetic-platform', 'dispatching', \(bind: keyID))
                        """)
                    .run()
                }
            }
            try await Self.insertPendingVersion(pending, paths: paths, on: sql)
            let replacement = Data(repeating: 0, count: 32)
            await #expect(throws: (any Error).self) {
                try await sql.raw("""
                    UPDATE integration_credential_versions SET state = 'aborted', credential_mac = \(bind: replacement)
                    WHERE id = \(bind: pending)
                    """)
                .run()
            }
            let rows = try await sql.raw("SELECT state FROM integration_credential_versions WHERE credential_id = \(bind: paths.credentialID)").all()
            #expect(try rows.map { try $0.decode(column: "state", as: String.self) } == ["dispatching"])
            #expect(sends.count.withLock { $0 } == 0)
        }
    }

    @Test
    func revocationReplaysOnlyTheReviewedPairAfterThePendingVersionSettles() async throws {
        try await Self.withRuntime { app, token, stale, researcher, sends in
            let paths = Paths()
            try await Self.verifyRotation(app, token: token, stale: stale, researcher: researcher, paths: paths)
            let sql = try #require(app.db as? any SQLDatabase)
            let pending = UUID()
            try await Self.insertPendingVersion(pending, paths: paths, on: sql)
            let path = paths.credential + "/revocation"
            let request = Components.Schemas.PlatformInferenceCredentialRevocationInput(
                route: Self.route, expectedActiveVersionId: paths.version, expectedPendingVersionId: pending.uuidString
            )
            try await Self.put(request, path: path, token: token, on: app)
            try await sql.raw("UPDATE integration_credential_versions SET state = 'aborted' WHERE id = \(bind: pending)").run()
            try await Self.put(request, path: path, token: token, on: app)
            var changed = request
            changed.expectedPendingVersionId = nil
            try await Self.put(changed, path: path, token: token, on: app, expecting: .conflict)
            changed = request
            changed.expectedActiveVersionId = nil
            try await Self.put(changed, path: path, token: token, on: app, expecting: .conflict)
            let stored = paths.version.lowercased() + "/" + pending.uuidString.lowercased()
            #expect(try await Self.credentialAuditVersions(.platformIntegrationCredentialRevoked, paths: paths, on: sql) == [stored])
            #expect(sends.count.withLock { $0 } == 1)
        }
    }
}
