// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer
import Vapor


struct InferenceServingConfigurationTests {
    static let ownerGroupID = "A0000000-0000-4000-8000-000000000001"
    static let otherGroupID = "A0000000-0000-4000-8000-000000000002"
    private static let ownerSecretID = "synthetic-\(ownerGroupID.lowercased())"
    private static let otherSecretID = "synthetic-\(otherGroupID.lowercased())"
    private static let secretMember = #""secretID":"\#(ownerSecretID)""#
    private static let ownerMember = #""ownerGroupID":"\#(ownerGroupID)","#
    static let route = """
        {"id":"synthetic","generation":1,"revision":"reviewed","endpoint":"https://provider.example/v1",
         "model":"test-model","upstreamAllowanceID":"shared-test","dataHandlingPolicy":"fixture-policy","storeResponses":false,
         \(ownerMember)"secretProjectNumber":1,\(secretMember),"inputBytes":8192,"outputBytes":4096,"inputTokens":2048,
         "outputTokens":1024,"wireBytes":16384,"timeoutSeconds":15}
        """
    private static let key = Data(repeating: 0, count: 32).base64EncodedString()
    private static let keyring = Data("""
        {"version":1,"currentKeyID":"test","keys":[{"id":"test","keyBase64":"\(key)"}]}
        """.utf8)

    static func decode(_ entries: String) throws -> InferenceServingConfiguration {
        try .init(routeBytes: Data("{\"version\":1,\"routes\":[\(entries)]}".utf8), keyBytes: keyring)
    }

    @Test
    func absentConfigurationAndPartialOptIn() throws {
        #expect(try InferenceServingConfiguration.load(environment: [:]) == nil)
        #expect(throws: InferenceServingConfiguration.Failure.self) {
            try InferenceServingConfiguration.load(environment: ["INFERENCE_KEYS_FILE": "/unused/keys"])
        }
    }

    @Test
    func routeEvidenceBindsWhatTheRuntimeConsumes() throws {
        let initial = try #require(Self.decode(Self.route).routes.first)
        let reordered = try #require(Self.decode(" \n" + Self.route).routes.first)
        #expect(try initial.evidenceSHA256() == reordered.evidenceSHA256())
        for (original, changed) in [
            ("provider.example", "other.example"), ("test-model", "alternate"),
            ("shared-test", "different"), ("fixture-policy", "different-policy"),
            ("\"inputTokens\":2048", "\"inputTokens\":4096"), ("\"secretProjectNumber\":1", "\"secretProjectNumber\":2")
        ] {
            let alternate = try #require(Self.decode(Self.route.replacingOccurrences(of: original, with: changed)).routes.first)
            #expect(try initial.evidenceSHA256() != alternate.evidenceSHA256())
        }
    }

    @Test(arguments: ["", #""ownerGroupID":null,"#, #""ownerGroupID":1,"#, #""ownerGroupID":"malformed","#])
    func requiresExplicitOwnerGroupUUID(_ replacement: String) {
        let route = Self.route.replacingOccurrences(of: Self.ownerMember, with: replacement)
        #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
            try Self.decode(route)
        }
    }

    @Test
    func resourceCannotChangeOwnersAcrossRouteDocuments() throws {
        let secondRoute = Self.route.replacingOccurrences(of: #""id":"synthetic""#, with: #""id":"alternate""#)
        let otherOwner = secondRoute.replacingOccurrences(of: Self.ownerGroupID, with: Self.otherGroupID)
        for entries in [otherOwner, Self.route + "," + otherOwner] {
            #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
                try Self.decode(entries)
            }
        }
        #expect(try Self.decode(Self.route + "," + secondRoute).routes.count == 2)
        let otherSecret = otherOwner.replacingOccurrences(of: Self.ownerSecretID, with: Self.otherSecretID)
        let alternate = try #require(Self.decode(otherSecret).routes.first)
        let original = try #require(Self.decode(secondRoute).routes.first)
        #expect(try original.evidenceSHA256() != alternate.evidenceSHA256())
        #expect(try Self.decode(Self.route + "," + otherSecret).routes.count == 2)
    }

    @Test
    func platformRouteKeepsOneSecretResourcePerTeam() throws {
        let members = #""teamSecretIDs":{"\#(Self.ownerGroupID)":"\#(Self.ownerSecretID)","\#(Self.otherGroupID)":"\#(Self.otherSecretID)"}"#
        let route = Self.route.replacingOccurrences(of: Self.ownerMember, with: "")
            .replacingOccurrences(of: Self.secretMember, with: members)
        let configuration = try Self.decode(route)
        let resources = try #require(configuration.routes.first).credentialResources()
        #expect(Set(resources.values.map(\.name)).count == 2)
        #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
            try Self.decode(route.replacingOccurrences(of: Self.otherSecretID, with: Self.ownerSecretID))
        }
        #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
            try Self.decode(route.replacingOccurrences(of: Self.otherGroupID, with: Self.ownerGroupID.lowercased()))
        }
    }

    /// A longer timeout could send a request after its reservation stopped counting as a possible send.
    @Test
    func refusesATimeoutAboveTheDispatchWindow() throws {
        func route(timeout: Int) -> String {
            Self.route.replacingOccurrences(of: #""timeoutSeconds":15"#, with: #""timeoutSeconds":\#(timeout)"#)
        }
        _ = try Self.decode(route(timeout: InferenceLedgerSchema.authoringDispatchWindowSeconds))
        #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
            try Self.decode(route(timeout: InferenceLedgerSchema.authoringDispatchWindowSeconds + 1))
        }
    }

    @Test
    func registeredRouteIssuesStoresOnlyToItsOwner() async throws {
        let configuration = try Self.decode(Self.route)
        let route = try #require(configuration.routes.first)
        let owner = try #require(UUID(uuidString: Self.ownerGroupID))
        let otherGroup = try #require(UUID(uuidString: Self.otherGroupID))
        let connection = UUID()
        let app = try await TestApp.makeApplication()
        do {
            let registration = try route.registration(
                encryption: configuration.encryption,
                transport: { _, _, _ in
                    Issue.record("Creating a store must not prepare a request")
                    throw ManagedInferenceCredentialStore.Failure.unavailable
                },
                hostedClient: HostedAuthoringTransport.makeClient(application: app)
            )
            await #expect(throws: InferenceConnectionService.Failure.unavailable) {
                try await registration.credentialStore(otherGroup, connection)
            }
            _ = try await registration.credentialStore(owner, connection)
            #expect(registration.platformCredentialVault == nil)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }

    @Test
    func rejectsDuplicateRoutesAndUnusableEndpoints() throws {
        for endpoint in ["http://provider.example/v1", "https://user@provider.example/v1", "https://provider.example/v1?token=x"] {
            #expect(throws: InferenceServingConfiguration.Failure.self) {
                try Self.decode(Self.route.replacingOccurrences(of: "https://provider.example/v1", with: endpoint))
            }
        }
        #expect(throws: InferenceServingConfiguration.Failure.self) {
            try Self.decode(Self.route + "," + Self.route)
        }
    }

    @Test
    func routeConfigurationRequiresExplicitDisabledStorage() throws {
        for replacement in [
            "", #""storeResponses":true,"#, #""storeResponses":null,"#, #""storeResponses":0,"#,
            #""storeResponses":false,"storeResponses":true,"#,
            #""storeResponses":true,"storeResponses":false,"#,
            #""storeResponses":false,"store\u0052esponses":true,"#,
            #""store\u0052esponses":true,"storeResponses":false,"#
        ] {
            let route = Self.route.replacingOccurrences(of: #""storeResponses":false,"#, with: replacement)
            #expect(throws: InferenceServingConfiguration.Failure.self) {
                try Self.decode(route)
            }
        }
    }

    @Test(arguments: [
        #""currentKeyID":"test","currentKeyID":"unknown""#,
        #""currentKeyID":"unknown","currentKeyID":"test""#,
        #""currentKeyID":"test","currentKey\u0049D":"unknown""#
    ])
    func rejectsDuplicateKeyringMembers(_ members: String) {
        let keyring = String(decoding: Self.keyring, as: UTF8.self)
            .replacingOccurrences(of: #""currentKeyID":"test""#, with: members)
        #expect(throws: InferenceServingConfiguration.Failure.self) {
            try InferenceServingConfiguration(
                routeBytes: Data("{\"version\":1,\"routes\":[\(Self.route)]}".utf8),
                keyBytes: Data(keyring.utf8)
            )
        }
    }

    @Test(arguments: [
        (#""storeResponses":false"#, #""store_responses":true"#),
        (#""storeResponses":false"#, #""store_\u0072esponses":true"#),
        (#""upstreamAllowanceID":"shared-test""#, #""upstream_allowance_id":"wrong""#),
        (#""wireBytes":16384"#, #""wire_bytes":1"#)
    ])
    func refusesRouteAliasesInEitherOrder(_ canonical: String, _ alias: String) {
        for members in [canonical + "," + alias, alias + "," + canonical] {
            let route = Self.route.replacingOccurrences(of: canonical, with: members)
            #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
                try Self.decode(route)
            }
        }
    }

    @Test(arguments: [
        (#""currentKeyID":"test""#, #""current_key_id":"unknown""#),
        (#""currentKeyID":"test""#, #""current\u212aeyID":"unknown""#),
        (#""currentKeyID":"test""#, #""current_\u006bey_id":"unknown""#),
        (#""keyBase64":"\#(Self.key)""#, #""key_base64":"unknown""#)
    ])
    func refusesKeyringAliasesInEitherOrder(_ canonical: String, _ alias: String) {
        for members in [canonical + "," + alias, alias + "," + canonical] {
            let keyring = String(decoding: Self.keyring, as: UTF8.self).replacingOccurrences(of: canonical, with: members)
            #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
                try InferenceServingConfiguration(
                    routeBytes: Data("{\"version\":1,\"routes\":[\(Self.route)]}".utf8), keyBytes: Data(keyring.utf8)
                )
            }
        }
    }

    @Test
    func requiresByteExactDecodedKeyringNames() throws {
        let keyring = String(decoding: Self.keyring, as: UTF8.self)
        let canonical = keyring.replacingOccurrences(of: "currentKeyID", with: #"current\u004beyID"#)
        let alternate = keyring.replacingOccurrences(of: "currentKeyID", with: #"current\u212aeyID"#)
        let routes = Data("{\"version\":1,\"routes\":[\(Self.route)]}".utf8)
        _ = try InferenceServingConfiguration(routeBytes: routes, keyBytes: Data(canonical.utf8))
        #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) {
            try InferenceServingConfiguration(routeBytes: routes, keyBytes: Data(alternate.utf8))
        }
    }

    @Test
    func hostedRequestRequiresExplicitDisabledStorageOnTheWire() throws {
        let document = HostedAuthoringInference.Document(bytes: Data("fixture bytes".utf8), format: .pdf)
        let json = """
            {"model":"test-model","max_output_tokens":8,"store":false,
             "input":[{"content":"synthetic passage"},{"content":[{"type":"input_file","filename":"\(document.filename)",
             "file_data":"data:\(document.mediaType);base64,\(document.bytes.base64EncodedString())"}]}]}
            """
        try HostedAuthoringWireRequest.validate(
            Data(json.utf8), model: "test-model", outputTokens: 8, document: document
        )
        for replacement in [
            "", #""store":true,"#, #""store":null,"#, #""store":0,"#,
            #""store":false,"store":true,"#,
            #""store":true,"store":false,"#,
            #""store":false,"st\u006fre":true,"#,
            #""st\u006fre":true,"store":false,"#
        ] {
            let different = json.replacingOccurrences(of: #""store":false,"#, with: replacement)
            #expect(throws: HostedAuthoringDispatchGate.Refusal.self) {
                try HostedAuthoringWireRequest.validate(
                    Data(different.utf8), model: "test-model", outputTokens: 8, document: document
                )
            }
        }
    }

    @Test
    func rejectsInvalidWorkloadTokenWithoutTransport() throws {
        let valid = Data("""
            {"access_token":"synthetic-token","expires_in":900,"token_type":"Bearer"}
            """.utf8)
        #expect(try ManagedInferenceCredentialStore.decodeWorkloadToken(valid) == "synthetic-token")
        for json in [
            #"{"access_token":"contains space","expires_in":900,"token_type":"Bearer"}"#,
            #"{"access_token":"synthetic","expires_in":0,"token_type":"Bearer"}"#,
            #"{"access_token":"synthetic","expires_in":900,"token_type":"Unknown"}"#
        ] {
            #expect(throws: ManagedInferenceCredentialStore.Failure.self) {
                try ManagedInferenceCredentialStore.decodeWorkloadToken(Data(json.utf8))
            }
        }
    }
}


extension InferenceServingConfigurationTests {
    private static func withPlatformResource(_ route: String, project: Int = 2, secretID: String = "shared-platform") -> String {
        route.replacingOccurrences(
            of: #""timeoutSeconds":15"#,
            with: #""timeoutSeconds":15,"platformSecretProjectNumber":\#(project),"platformSecretID":"\#(secretID)""#
        )
    }

    static func platformFixtureConfiguration() throws -> InferenceServingConfiguration {
        try decode(withPlatformResource(route))
    }

    @Test
    func platformResourceIsSeparateFromTheExactTeamResources() throws {
        let members = #""teamSecretIDs":{"\#(Self.ownerGroupID)":"\#(Self.ownerSecretID)","\#(Self.otherGroupID)":"\#(Self.otherSecretID)"}"#
        let teamRoute = Self.route.replacingOccurrences(of: Self.ownerMember, with: "")
            .replacingOccurrences(of: Self.secretMember, with: members)
        let legacy = try #require(Self.decode(teamRoute).routes.first)
        #expect(try legacy.platformCredentialResource() == nil)

        let shared = try #require(Self.decode(Self.withPlatformResource(teamRoute)).routes.first)
        let owner = try #require(UUID(uuidString: Self.ownerGroupID))
        let other = try #require(UUID(uuidString: Self.otherGroupID))
        let resources = try shared.credentialResources()
        #expect(try resources.mapValues(\.name) == legacy.credentialResources().mapValues(\.name))
        #expect(resources[owner]?.name == "projects/1/secrets/\(Self.ownerSecretID)")
        #expect(resources[other]?.name == "projects/1/secrets/\(Self.otherSecretID)")
        #expect(try shared.platformCredentialResource()?.name == "projects/2/secrets/shared-platform")
    }

    @Test
    func rejectsIncompleteAndInvalidPlatformResources() throws {
        for fields in [
            #""platformSecretProjectNumber":2"#,
            #""platformSecretID":"shared-platform""#,
            #""platformSecretProjectNumber":0,"platformSecretID":"shared-platform""#,
            #""platformSecretProjectNumber":2,"platformSecretID":"nested/shared-platform""#
        ] {
            let route = Self.route.replacingOccurrences(of: #""timeoutSeconds":15"#, with: #""timeoutSeconds":15,"# + fields)
            #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) { try Self.decode(route) }
        }
    }

    @Test
    func refusesToReuseEitherOwnershipNamespaceAcrossGenerations() throws {
        let shared = try #require(Self.decode(Self.withPlatformResource(Self.route, project: 1)).routes.first)
        let next = Self.route.replacingOccurrences(of: #""generation":1"#, with: #""generation":2"#)
        let platformID = try #require(shared.platformSecretID)
        let legacyTeamCollision = next.replacingOccurrences(of: Self.ownerSecretID, with: platformID)
        let mappedTeamCollision = next.replacingOccurrences(of: Self.ownerMember, with: "")
            .replacingOccurrences(of: Self.secretMember, with: #""teamSecretIDs":{"\#(Self.ownerGroupID)":"\#(platformID)"}"#)
        for collision in [
            legacyTeamCollision, mappedTeamCollision,
            Self.withPlatformResource(Self.route, project: 1, secretID: Self.ownerSecretID),
            Self.withPlatformResource(next, project: 1, secretID: Self.ownerSecretID),
            Self.withPlatformResource(next, project: 2, secretID: Self.otherSecretID)
        ] {
            #expect(throws: InferenceServingConfiguration.Failure.invalidConfiguration) { try Self.decode(collision) }
        }
    }

    @Test
    func platformMappingChangesRouteEvidence() throws {
        let baseline = try #require(Self.decode(Self.route).routes.first).evidenceSHA256()
        let configured = Self.withPlatformResource(Self.route)
        let digest = try #require(Self.decode(configured).routes.first).evidenceSHA256()
        #expect(baseline != digest)
        for alternate in [
            Self.withPlatformResource(Self.route, project: 3),
            Self.withPlatformResource(Self.route, secretID: "replacement-platform"),
            configured.replacingOccurrences(of: #""generation":1"#, with: #""generation":2"#)
        ] {
            #expect(try #require(Self.decode(alternate).routes.first).evidenceSHA256() != digest)
        }
    }
}
