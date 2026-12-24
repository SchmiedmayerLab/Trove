// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import Crypto
import Fluent
import Foundation
import GroveVapor
import SQLKit
import Vapor


/// Deployment-owned route policy and encryption keys. Database registration must match before serving.
struct InferenceServingConfiguration: Sendable {
    struct Route: Codable, Sendable, InferenceJSON.Fields {
        enum CodingKeys: String, CodingKey, CaseIterable {
            case id, generation, revision, endpoint, model, upstreamAllowanceID, dataHandlingPolicy, storeResponses
            case ownerGroupID, secretProjectNumber, secretID, teamSecretIDs
            case platformTeamIDs, teamAWSSecret
            case platformSecretProjectNumber, platformSecretID, platformAWSSecret
            case inputBytes, outputBytes, inputTokens, outputTokens, wireBytes, timeoutSeconds
        }

        let id: String
        let generation: Int64
        let revision: String
        let endpoint: String
        let model: String
        let upstreamAllowanceID: String
        let dataHandlingPolicy: String
        let storeResponses: Bool
        let ownerGroupID: UUID?
        let secretProjectNumber: UInt64?
        let secretID: String?
        // Only the multi-team Secret Manager layout names this map, and never as an empty map.
        // swiftlint:disable:next discouraged_optional_collection
        let teamSecretIDs: [String: String]?
        // Retain the reviewed order and lowercase spelling in the route evidence.
        // swiftlint:disable:next discouraged_optional_collection
        let platformTeamIDs: [String]?
        let platformSecretProjectNumber: UInt64?
        let platformSecretID: String?
        let teamAWSSecret: AWSSecretTarget?
        let platformAWSSecret: AWSSecretTarget?
        let inputBytes: Int
        let outputBytes: Int
        let inputTokens: Int
        let outputTokens: Int
        let wireBytes: Int
        let timeoutSeconds: Int

        func evidenceSHA256() throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var evidence = Data("trove-inference-responses-route-v1\n".utf8)
            evidence.append(try encoder.encode(self))
            return SHA256.hash(data: evidence).map { String(format: "%02x", $0) }.joined()
        }

        func credentialResources() throws -> [UUID: ManagedInferenceCredentialStore.Resource] {
            try credentialBindings().teamResources
        }

        fileprivate func credentialBindings() throws -> (teamResources: [UUID: ManagedInferenceCredentialStore.Resource], platformTeams: Set<UUID>) {
            guard (1...120).contains(id.utf8.count), generation > 0,
                  (1...128).contains(revision.utf8.count),
                  (1...120).contains(upstreamAllowanceID.utf8.count),
                  (1...1024).contains(dataHandlingPolicy.utf8.count), !storeResponses,
                  [id, revision, upstreamAllowanceID].allSatisfy({ !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }),
                  (1...120).contains(model.utf8.count),
                  model.utf8.allSatisfy({ (33...126).contains($0) }),
                  (1...120).contains(timeoutSeconds),
                  let url = URL(string: endpoint, encodingInvalidCharacters: false),
                  url.absoluteString == endpoint, url.scheme == "https", let host = url.host(), !host.isEmpty,
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                  (1...2_097_152).contains(wireBytes), (1...wireBytes).contains(inputBytes),
                  (1...2_097_152).contains(outputBytes),
                  (1...Int(Int32.max)).contains(inputTokens), (1...Int(Int32.max)).contains(outputTokens) else {
                throw Failure.invalidConfiguration
            }
            if teamAWSSecret != nil || platformTeamIDs != nil {
                return ([:], try configuredAWSTeamBindings())
            }
            if let ownerGroupID, let secretID, teamSecretIDs == nil {
                return ([ownerGroupID: try credentialResource(for: ownerGroupID, secretID: secretID)], [])
            }
            guard ownerGroupID == nil, secretID == nil, let teamSecretIDs, !teamSecretIDs.isEmpty else {
                throw Failure.invalidConfiguration
            }
            var resources: [UUID: ManagedInferenceCredentialStore.Resource] = [:]
            for (group, secret) in teamSecretIDs {
                guard let id = UUID(uuidString: group), resources[id] == nil else { throw Failure.invalidConfiguration }
                resources[id] = try credentialResource(for: id, secretID: secret)
            }
            return (resources, Set(resources.keys))
        }

        private func configuredAWSTeamBindings() throws -> Set<UUID> {
            guard secretProjectNumber == nil, secretID == nil, teamSecretIDs == nil else { throw Failure.invalidConfiguration }
            try teamAWSSecret?.validateTeamNamespace()
            if ownerGroupID != nil, teamAWSSecret != nil, platformTeamIDs == nil {
                return []
            }
            guard ownerGroupID == nil, let platformTeamIDs, platformAWSSecret != nil || platformSecretProjectNumber != nil,
                  !platformTeamIDs.isEmpty else { throw Failure.invalidConfiguration }
            var teams: Set<UUID> = []
            for group in platformTeamIDs {
                guard let id = UUID(uuidString: group), id.uuidString.lowercased() == group,
                      teams.insert(id).inserted else { throw Failure.invalidConfiguration }
            }
            return teams
        }

        private func credentialResource(for owner: UUID, secretID: String) throws -> ManagedInferenceCredentialStore.Resource {
            // A resource name cannot change team ownership after the deployment configuration changes.
            let ownerSuffix = "-" + owner.uuidString.lowercased()
            guard let secretProjectNumber, secretID.hasSuffix(ownerSuffix) else { throw Failure.invalidConfiguration }
            return try .init(projectNumber: secretProjectNumber, secretID: secretID)
        }

        func platformCredentialResource() throws -> ManagedCredentialVault.Resource? {
            try platformAWSSecret?.validatePlatformNamespace()
            if platformSecretProjectNumber == nil, platformSecretID == nil {
                return nil
            }
            // Team resources end in a group UUID. Keep the platform namespace disjoint across route generations.
            guard platformAWSSecret == nil,
                  let platformSecretProjectNumber, let platformSecretID, platformSecretID.hasSuffix("-platform") else {
                throw Failure.invalidConfiguration
            }
            return try .init(projectNumber: platformSecretProjectNumber, secretID: platformSecretID)
        }

        func budget() -> HostedAuthoringInference.Budget {
            .init(inputBytes: inputBytes, outputBytes: outputBytes, inputTokens: inputTokens, outputTokens: outputTokens)
        }
    }

    private struct RouteEntry: Decodable {
        let value: Route

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: Route.CodingKeys.self)
            let credentialKeys: [Route.CodingKeys] = [
                .ownerGroupID, .secretProjectNumber, .secretID, .teamSecretIDs, .platformTeamIDs,
                .platformSecretProjectNumber, .platformSecretID, .platformAWSSecret, .teamAWSSecret
            ]
            // Optional decoding loses the difference between an omitted field and an explicit null.
            for key in credentialKeys where fields.contains(key) {
                guard try !fields.decodeNil(forKey: key) else { throw Failure.invalidConfiguration }
            }
            value = try InferenceJSON.Object<Route>(from: decoder).value
        }
    }

    private struct Routes: InferenceJSON.Fields {
        enum CodingKeys: String, CodingKey, CaseIterable {
            case version, routes
        }

        let version: Int
        let routes: [RouteEntry]
    }

    private struct KeyringEntry: InferenceJSON.Fields {
        enum CodingKeys: String, CodingKey, CaseIterable {
            case id, keyBase64
        }

        let id: String
        let keyBase64: String
    }

    private struct Keyring: InferenceJSON.Fields {
        enum CodingKeys: String, CodingKey, CaseIterable {
            case version, currentKeyID, keys
        }

        let version: Int
        let currentKeyID: String
        let keys: [InferenceJSON.Object<KeyringEntry>]
    }

    enum Failure: Error {
        case invalidConfiguration
    }

    let routes: [Route]
    let encryption: CredentialEncryption

    init(routeBytes: Data, keyBytes: Data) throws {
        do {
            let document = try InferenceJSON.decode(InferenceJSON.Object<Routes>.self, from: routeBytes).value
            let keyring = try InferenceJSON.decode(InferenceJSON.Object<Keyring>.self, from: keyBytes).value
            let decodedRoutes = document.routes.map(\.value)
            guard document.version == 1, keyring.version == 1,
                  (1...8).contains(keyring.keys.count),
                  Set(decodedRoutes.map { Data($0.id.utf8) }).count == decodedRoutes.count else {
                throw Failure.invalidConfiguration
            }
            var awsTargets: [AWSSecretTarget] = []
            for route in decodedRoutes {
                _ = try route.credentialResources()
                _ = try route.platformCredentialResource()
                for target in [route.teamAWSSecret, route.platformAWSSecret].compactMap({ $0 }) {
                    guard !awsTargets.contains(where: target.overlaps) else { throw Failure.invalidConfiguration }
                    awsTargets.append(target)
                }
            }
            var keys: [String: SymmetricKey] = [:]
            for key in keyring.keys.map(\.value) {
                guard keys[key.id] == nil, let decoded = Data(base64Encoded: key.keyBase64), decoded.count == 32,
                      decoded.base64EncodedString() == key.keyBase64 else { throw Failure.invalidConfiguration }
                keys[key.id] = SymmetricKey(data: decoded)
            }
            encryption = try CredentialEncryption(currentKeyID: keyring.currentKeyID, keys: keys)
            routes = decodedRoutes
        } catch {
            throw Failure.invalidConfiguration
        }
    }

    static func load(environment: [String: String]) throws -> Self? {
        let routes = environment["INFERENCE_CONFIGURATION_FILE"]
        let keys = environment["INFERENCE_KEYS_FILE"]
        guard routes != nil || keys != nil else {
            return nil
        }
        guard let routes, let keys else { throw Failure.invalidConfiguration }
        do {
            return try .init(
                routeBytes: ProviderConfigurationFile.read(path: routes),
                keyBytes: ProviderConfigurationFile.read(path: keys, containsSecrets: true)
            )
        } catch {
            throw Failure.invalidConfiguration
        }
    }
}


extension InferenceServingConfiguration {
    static func configured(
        application: Application, environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> InferenceConnectionHTTPRuntime? {
        let configuration = try load(environment: environment)
        let role = environment["INFERENCE_PLATFORM_ADMIN_ROLE"]
        if let role {
            guard let researcherRole = environment["KEYCLOAK_RESEARCHER_ROLE"],
                  let participantRole = environment["KEYCLOAK_PARTICIPANT_ROLE"],
                  !role.isEmpty, role.utf8.count <= 255, role == role.trimmingCharacters(in: .whitespacesAndNewlines),
                  !role.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  role != researcherRole, role != participantRole else { throw Failure.invalidConfiguration }
        }
        guard configuration != nil || role != nil else {
            return nil
        }
        let authorization = application.grove[AuthorizationService.self]
        if let configuration {
            return try await configuration.runtime(
                application: application, authorization: authorization, platformAdminRole: role, environment: environment
            )
        }
        let service = InferenceConnectionService(database: application.db, authorization: authorization, routes: [:], platformCredentialRole: role)
        return .init(service: service, authentication: nil, platformAdminRole: role)
    }

    private func runtime(
        application: Application, authorization: AuthorizationService, platformAdminRole: String?, environment: [String: String]
    ) async throws -> InferenceConnectionHTTPRuntime {
        guard let sql = application.db as? any SQLDatabase else { throw Failure.invalidConfiguration }
        if routes.isEmpty {
            // Completed commands still need their verification keys after the last route is removed.
            let service = InferenceConnectionService(
                database: application.db, authorization: authorization, routes: [:], platformCredentialRole: platformAdminRole
            )
            return .init(service: service, authentication: encryption, platformAdminRole: platformAdminRole)
        }
        let needsGoogle = routes.contains { $0.secretProjectNumber != nil || $0.platformSecretProjectNumber != nil }
        let transport = needsGoogle ? try ManagedInferenceCredentialStore.gkeTransport(application: application) : nil
        let hostedClient = try HostedAuthoringTransport.makeClient(application: application)
        var registered: [Data: InferenceConnectionService.Route] = [:]
        for route in routes {
            let registration = try route.registration(
                encryption: encryption, transport: transport, hostedClient: hostedClient, environment: environment
            )
            let allowance = try await InferenceRouteRegistration.upstreamAllowanceID(route.id, registration, on: sql)
            if let allowance {
                guard allowance.utf8.elementsEqual(route.upstreamAllowanceID.utf8) else { throw Failure.invalidConfiguration }
            } else if try await !InferenceRouteRegistration.isRetired(route.id, on: sql) {
                throw Failure.invalidConfiguration
            }
            registered[Data(route.id.utf8)] = registration
        }
        let service = InferenceConnectionService(
            database: application.db, authorization: authorization, routes: registered, platformCredentialRole: platformAdminRole
        )
        return InferenceConnectionHTTPRuntime(service: service, authentication: encryption, platformAdminRole: platformAdminRole)
    }
}


extension InferenceServingConfiguration.Route {
    private func teamCredentialStore(
        for resources: [UUID: ManagedInferenceCredentialStore.Resource],
        encryption: CredentialEncryption,
        transport: ManagedInferenceCredentialStore.PrepareTransport?
    ) throws -> InferenceConnectionService.Route.CredentialStore? {
        guard !resources.isEmpty else {
            return nil
        }
        guard let transport else { throw InferenceServingConfiguration.Failure.invalidConfiguration }
        return { groupID, _ in
            guard let resource = resources[groupID] else { throw InferenceConnectionService.Failure.unavailable }
            return ManagedInferenceCredentialStore(resource: resource, encryption: encryption, prepareTransport: transport)
        }
    }

    func registration(
        encryption: CredentialEncryption,
        transport: ManagedInferenceCredentialStore.PrepareTransport?,
        hostedClient: HTTPClient,
        environment: [String: String] = [:]
    ) throws -> InferenceConnectionService.Route {
        guard let url = URL(string: endpoint, encodingInvalidCharacters: false) else {
            throw InferenceServingConfiguration.Failure.invalidConfiguration
        }
        let (resources, platformTeams) = try credentialBindings()
        let platformVault: InferenceConnectionService.Route.PlatformCredentialVault?
        if let resource = try platformCredentialResource() {
            guard let transport else { throw InferenceServingConfiguration.Failure.invalidConfiguration }
            let vault = ManagedCredentialVault(
                resource: resource, encryption: encryption, prepareTransport: ManagedInferenceCredentialStore.vaultTransport(from: transport)
            )
            platformVault = { _ in vault }
        } else if let platformAWSSecret {
            platformVault = try platformAWSSecret.platformVaultFactory(encryption: encryption, client: hostedClient, environment: environment)
        } else {
            platformVault = nil
        }
        let store: InferenceConnectionService.Route.CredentialStore?
        if let teamAWSSecret {
            let teams = ownerGroupID.map { Set([$0]) } ?? platformTeams
            store = try teamAWSSecret.teamStoreFactory(teams: teams, encryption: encryption, client: hostedClient, environment: environment)
        } else {
            store = try teamCredentialStore(for: resources, encryption: encryption, transport: transport)
        }
        let destination = HostedAuthoringRoute.GroveEndpoint(url: url, model: model)
        let hosted = HostedAuthoringRoute.grove(
            destination: destination, budget: budget(), maximumWireBytes: wireBytes, timeout: .seconds(timeoutSeconds), client: hostedClient
        )
        try hosted.validate()
        return .init(
            generation: generation,
            revision: revision,
            evidenceSHA256: try evidenceSHA256(),
            ownerGroupID: ownerGroupID,
            platformTeams: platformTeams,
            model: model,
            makeCheckSession: { credential, outputTokens, authorize in
                try destination.checkSession(
                    credential: credential,
                    outputTokens: outputTokens,
                    maximumWireBytes: wireBytes,
                    client: hostedClient,
                    authorize: authorize
                )
            },
            hostedAuthoring: hosted,
            platformCredentialVault: platformVault,
            credentialStore: store
        )
    }
}
