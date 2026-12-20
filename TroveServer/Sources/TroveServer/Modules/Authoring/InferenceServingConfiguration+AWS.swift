// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import Foundation


extension InferenceServingConfiguration {
    struct AWSSecretTarget: Codable, Sendable, InferenceJSON.Fields {
        enum CodingKeys: String, CodingKey, CaseIterable {
            case partition, region, accountID, secretNamespace
        }

        let partition: String
        let region: String
        let accountID: String
        let secretNamespace: String

        init(from decoder: any Decoder) throws {
            try InferenceJSON.requireMembers(CodingKeys.self, in: decoder)
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            partition = try fields.decode(String.self, forKey: .partition)
            region = try fields.decode(String.self, forKey: .region)
            accountID = try fields.decode(String.self, forKey: .accountID)
            secretNamespace = try fields.decode(String.self, forKey: .secretNamespace)
            let secret = try ManagedCredentialVault.AWSSecret(region: region, name: secretNamespace, accountID: accountID)
            guard partition == secret.partition else { throw Failure.invalidConfiguration }
        }

        private static func isValidPlatformNamespace(_ namespace: String) -> Bool {
            // Leave space for the separator and the lowercase credential UUID in the 96-byte vault name.
            namespace.hasSuffix("-platform") && namespace.utf8.first != 45 && namespace.utf8.count <= 59
        }

        static func platformSecretName(namespace: String, credentialID: UUID) throws -> String {
            guard isValidPlatformNamespace(namespace), ManagedCredentialVault.Resource.validAWSSegment(namespace) else {
                throw Failure.invalidConfiguration
            }
            return "\(namespace)-\(credentialID.uuidString.lowercased())"
        }

        func overlaps(_ other: Self) -> Bool {
            partition == other.partition && region == other.region && accountID == other.accountID
                && (secretNamespace == other.secretNamespace || secretNamespace.hasPrefix(other.secretNamespace + "-")
                    || other.secretNamespace.hasPrefix(secretNamespace + "-"))
        }

        func validatePlatformNamespace() throws {
            guard Self.isValidPlatformNamespace(secretNamespace) else { throw Failure.invalidConfiguration }
        }

        func validateTeamNamespace() throws {
            guard AWSTeamCredentialVault.isValidNamespace(secretNamespace) else { throw Failure.invalidConfiguration }
        }

        private func validateWorkload(in environment: [String: String]) throws {
            guard let workload = try? ManagedCredentialVault.AWSSecret(region: region, name: secretNamespace, environment: environment),
                  workload.accountID == accountID else { throw Failure.invalidConfiguration }
        }

        func platformVaultFactory(
            encryption: CredentialEncryption, client: HTTPClient, environment: [String: String]
        ) throws -> InferenceConnectionService.Route.PlatformCredentialVault {
            try validatePlatformNamespace()
            try validateWorkload(in: environment)
            return { credentialID in
                let name = try Self.platformSecretName(namespace: secretNamespace, credentialID: credentialID)
                let secret = try ManagedCredentialVault.AWSSecret(region: region, name: name, accountID: accountID)
                return .awsVault(secret: secret, encryption: encryption, httpClient: client)
            }
        }

        func teamStoreFactory(
            teams: Set<UUID>, encryption: CredentialEncryption, client: HTTPClient, environment: [String: String]
        ) throws -> InferenceConnectionService.Route.CredentialStore {
            try validateTeamNamespace()
            try validateWorkload(in: environment)
            return { groupID, connectionID in
                guard teams.contains(groupID) else { throw InferenceConnectionService.Failure.unavailable }
                let name = try AWSTeamCredentialVault.secretName(namespace: secretNamespace, groupID: groupID, connectionID: connectionID)
                let secret = try ManagedCredentialVault.AWSSecret(region: region, name: name, accountID: accountID)
                let vault = ManagedCredentialVault.awsVault(secret: secret, encryption: encryption, httpClient: client)
                return try .init(aws: AWSTeamCredentialVault(
                    secret: secret, vault: vault, namespace: secretNamespace, groupID: groupID, connectionID: connectionID
                ))
            }
        }
    }
}
