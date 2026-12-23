// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import Foundation
import Vapor


/// The cloud secret that holds the provider key which the deployment imports into the platform credential vault.
///
/// `INFERENCE_CREDENTIAL_SOURCE` names it as `aws-secrets-manager/REGION/NAME` for an AWS Secrets Manager secret in the
/// account of the workload role, or as `projects/NUMBER/secrets/ID` for a Google Secret Manager secret, whose latest
/// version is read with the GKE workload identity. The value is the key itself, as an operator wrote it.
enum InferenceCredentialSource {
    enum Failure: Error, CustomStringConvertible {
        case invalidConfiguration

        var description: String {
            "Invalid INFERENCE_CREDENTIAL_SOURCE: expected aws-secrets-manager/REGION/NAME or projects/NUMBER/secrets/ID"
        }
    }

    private struct AccessedVersion: Decodable {
        struct Payload: Decodable {
            let data: Data
        }

        let name: String
        let payload: Payload
    }

    static func configured(
        application: Application, environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> InferenceProvisioning.ReadCredential? {
        guard let value = environment["INFERENCE_CREDENTIAL_SOURCE"], !value.isEmpty else {
            return nil
        }
        let parts = value.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 3, parts[0] == "aws-secrets-manager" {
            guard let secret = try? ManagedCredentialVault.AWSSecret(region: parts[1], name: parts[2], environment: environment) else {
                throw Failure.invalidConfiguration
            }
            let client = try HostedAuthoringTransport.makeClient(application: application)
            return {
                try await ManagedCredentialVault.awsCurrentSecretString(secret, httpClient: client)
            }
        }
        guard parts.count == 4, parts[0] == "projects", parts[2] == "secrets", let number = UInt64(parts[1]),
              String(number) == parts[1], let resource = try? ManagedCredentialVault.Resource(projectNumber: number, secretID: parts[3]),
              resource.name == value else {
            throw Failure.invalidConfiguration
        }
        let transport = try ManagedInferenceCredentialStore.gkeTransport(application: application)
        return {
            try await latestVersion(of: resource, transport: ManagedInferenceCredentialStore.vaultTransport(from: transport))
        }
    }

    static func latestVersion(
        of resource: ManagedCredentialVault.Resource, transport: ManagedCredentialVault.PrepareTransport
    ) async throws -> Data {
        guard let destination = URL(string: "https://secretmanager.googleapis.com/v1/\(resource.name)/versions/latest:access") else {
            throw Failure.invalidConfiguration
        }
        let start = try await transport(.get, destination, nil)
        let pending = try start()
        let prefix = resource.name + "/versions/"
        guard let accessed = try? JSONDecoder().decode(AccessedVersion.self, from: await pending.response()),
              accessed.name.hasPrefix(prefix), let version = Int64(accessed.name.dropFirst(prefix.count)), version > 0 else {
            throw ManagedCredentialVault.Failure.unavailable
        }
        return accessed.payload.data
    }
}
