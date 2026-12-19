// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor
import VaporTesting


extension InferenceConnectionServiceTests {
    @Test(arguments: [false, true])
    func credentialCommandReplaysOverHTTPWithNoConfiguredRoutes(pending: Bool) async throws {
        let fixture = Fixture(revokeOnSecondSend: false)
        let group = Fixture.teamID
        let authority = GrantorAuthorityProvider { fixture.fetch($0) }
        let key = Data(repeating: 0x41, count: 32)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = try Self.writeReplaySettings(to: directory, key: key)
        for (setting, path) in settings {
            #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
                try InferenceServingConfiguration.load(environment: [setting: path])
            }
        }
        let requestID = UUID()

        try await TestApp.withApp(
            token: .researcher(groups: ["/Inference/admin"]), grantorAuthority: authority, inferenceConnections: { app in
                try await GroupFixtures.createGroup(on: app.db, id: group, name: "Inference")
                try await InferenceConnectionServiceTests.grantActors(on: app.db)
                let registered = try await Self.service(fixture, database: app.db, ownerGroupID: group)
                let service = if pending {
                    try Self.configuredService(fixture, database: app.db, generation: 1, ownerGroupID: group, beforePrepare: {
                        throw ManagedCredentialVault.Failure.unavailable
                    })
                } else {
                    registered
                }
                let authentication = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(data: key)])
                return .init(service: service, authentication: authentication)
            }
        ) { app, token in
            let path = "\(apiBasePath)/groups/\(group)/inference-connections"
            let client = try app.testing(method: .running(hostname: "127.0.0.1", port: 0))
            let original = try await Self.createCredentialOverHTTP(Self.credential, requestID: requestID, path: path, token: token, client: client)
            try #require(original.status == (pending ? .serviceUnavailable : .created))
            let before = try await Self.credentialHTTPRows(on: app)
            #expect(Array(before.prefix(3)) == [1, 1, pending ? 0 : 1])
            try await TestDatabase.withRestartedApplication(app) { reopened in
                try await Self.configureReplayHTTP(on: reopened, settings: settings, authority: authority)
                try await Self.expectCredentialHTTPReplay(
                    pending ? nil : original, requestID: requestID, path: path, app: reopened, token: token
                )
                #expect(try await Self.credentialHTTPRows(on: reopened) == before)
                #expect(fixture.starts == (pending ? 0 : 1))
            }
        }
    }
}


extension InferenceConnectionServiceTests {
    private static let credential = "synthetic-original"

    private static func writeReplaySettings(to directory: URL, key: Data) throws -> [String: String] {
        let routes = directory.appendingPathComponent("routes.json")
        let keys = directory.appendingPathComponent("keys.json")
        let keyring = """
            {"version":1,"currentKeyID":"fixture","keys":[{"id":"fixture","keyBase64":"\(key.base64EncodedString())"}]}
            """
        let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        try #require(FileManager.default.createFile(atPath: routes.path, contents: Data(#"{"version":1,"routes":[]}"#.utf8), attributes: permissions))
        try #require(FileManager.default.createFile(atPath: keys.path, contents: Data(keyring.utf8), attributes: permissions))
        return ["INFERENCE_CONFIGURATION_FILE": routes.path, "INFERENCE_KEYS_FILE": keys.path]
    }

    private static func configureReplayHTTP(
        on app: Application, settings: [String: String], authority: GrantorAuthorityProvider
    ) async throws {
        try await configureServices(
            for: app,
            storageProvider: InMemoryObjectStorageProvider(),
            validator: FHIRValidationClient(application: app),
            sourceKeyring: TestApp.sourceKeyring(),
            grantorAuthority: authority
        )
        let configured = try await InferenceServingConfiguration.configured(application: app, environment: settings)
        let runtime = try #require(configured)
        try await runtime.service.validateRouteRegistrations()
        #expect(runtime.service.routes.isEmpty)
        _ = try await TestApp.configureTransport(for: app, inferenceConnections: runtime)
    }

    private static func createCredentialOverHTTP(
        _ credential: String, requestID: UUID, path: String, token: String?, client: any TestingApplicationTester
    ) async throws -> TestingHTTPResponse {
        try await client.sendRequest(.POST, path, beforeRequest: { request in
            request.bearerAuth(token)
            request.headers.replaceOrAdd(name: "Idempotency-Key", value: requestID.uuidString)
            try request.encodeJSONBody(Components.Schemas.InferenceConnectionCreateInput(
                routeId: "registered", label: "Study authoring", credential: credential, requestedPurpose: .questionnaireAuthoring
            ))
        })
    }

    private static func expectCredentialHTTPReplay(
        _ original: TestingHTTPResponse?, requestID: UUID, path: String, app: Application, token: String?
    ) async throws {
        let client = try app.testing(method: .running(hostname: "127.0.0.1", port: 0))
        let changed = try await Self.createCredentialOverHTTP("synthetic-changed", requestID: requestID, path: path, token: token, client: client)
        #expect(changed.status == .conflict)
        let fresh = try await Self.createCredentialOverHTTP(Self.credential, requestID: UUID(), path: path, token: token, client: client)
        #expect(fresh.status == .serviceUnavailable)
        let replay = try await Self.createCredentialOverHTTP(Self.credential, requestID: requestID, path: path, token: token, client: client)
        guard let original else {
            #expect(replay.status == .serviceUnavailable)
            return
        }
        try #require(replay.status == .created)
        #expect(replay.headers.first(name: "Cache-Control") == "no-store")
        let decoder = JSONDecoder()
        let initialReceipt = try decoder.decode(Components.Schemas.InferenceCredentialWriteReceipt.self, from: Data(buffer: original.body))
        let replayedReceipt = try decoder.decode(Components.Schemas.InferenceCredentialWriteReceipt.self, from: Data(buffer: replay.body))
        #expect(replayedReceipt == initialReceipt)
    }

    private static func credentialHTTPRows(on app: Application) async throws -> [Int] {
        let sql = try #require(app.db as? any SQLDatabase)
        let query: SQLQueryString = """
            SELECT (SELECT COUNT(*) FROM inference_connections) AS connections,
                (SELECT COUNT(*) FROM inference_credential_commands) AS commands,
                (SELECT COUNT(*) FROM inference_credential_versions) AS credentials,
                (SELECT COUNT(*) FROM audit_events) AS audits
            """
        let row = try #require(try await sql.raw(query).first())
        return try ["connections", "commands", "credentials", "audits"].map { try row.decode(column: $0, as: Int.self) }
    }
}
