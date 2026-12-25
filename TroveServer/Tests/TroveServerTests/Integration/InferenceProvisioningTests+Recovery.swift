// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Fluent
import Foundation
import NIOHTTP1
import SotoCore
import SQLKit
import Synchronization
import Testing
@testable import TroveServer
import Vapor


/// A first write whose response was lost is recovered on the next run where the vault can locate the version that the
/// attempt created, as AWS Secrets Manager can by the request token.
extension InferenceProvisioningTests {
    /// A secret store with the semantics of AWS Secrets Manager: one secret per credential, versions named by the
    /// attempt identifier. A first write creates the secret and is refused when its name exists.
    final class SecretStore: Sendable {
        let names = Mutex<Set<String>>([])
        let versions = Mutex<[String: Data]>([:])
        /// The next writes that are stored but whose response is lost.
        let lostResponses = Mutex(0)
        let locates = Mutex(0)
        /// Runs once when the next write is answered, after it was stored or refused.
        let beforeNextWriteAnswer = Mutex<(@Sendable () async throws -> Void)?>(nil)
        /// Runs once when the next read is answered.
        let beforeNextReadAnswer = Mutex<(@Sendable () async throws -> Void)?>(nil)
        /// Runs once when the next lookup is answered, after the store looked.
        let beforeNextLocateAnswer = Mutex<(@Sendable () async throws -> Void)?>(nil)
        /// Whether the next write is refused without an effect.
        let refusesNextWrite = Mutex(false)

        func vault(for credentialID: UUID, encryption: CredentialEncryption) throws -> ManagedCredentialVault {
            let name = "trove-test-inference-platform-\(credentialID.uuidString.lowercased())"
            let resource = try ManagedCredentialVault.Resource(awsRegion: "us-west-2", secretName: name)
            let arn = "arn:aws:secretsmanager:us-west-2:123456789012:secret:\(name)-AbCdEf"
            return ManagedCredentialVault(resource: resource, encryption: encryption) { sealed, attempt, ownedSecretARN in
                let version = attempt.uuidString.lowercased()
                return {
                    guard !self.takeRefusal() else {
                        return .init(response: {
                            try await self.runHook(self.beforeNextWriteAnswer)
                            throw ManagedCredentialVault.Failure.rejected("ThrottlingException")
                        }, cancel: {})
                    }
                    guard self.names.withLock({ $0.insert(name).inserted }) || ownedSecretARN != nil else {
                        return .init(response: { throw ManagedCredentialVault.Failure.rejected("ResourceExistsException") }, cancel: {})
                    }
                    self.versions.withLock { $0[version] = sealed }
                    let lost = self.lostResponses.withLock { remaining in
                        defer { remaining = max(0, remaining - 1) }
                        return remaining > 0
                    }
                    return .init(response: {
                        try await self.runHook(self.beforeNextWriteAnswer)
                        guard !lost else { throw ManagedCredentialVault.Failure.unavailable }
                        return .init(resource: resource.name, version: version, secretARN: arn)
                    }, cancel: {})
                }
            } prepareRead: { reference in
                {
                    .init(response: {
                        try await self.runHook(self.beforeNextReadAnswer)
                        guard reference.secretARN == arn, let bytes = self.versions.withLock({ $0[reference.version] }) else {
                            throw ManagedCredentialVault.Failure.unavailable
                        }
                        return bytes
                    }, cancel: {})
                }
            } prepareLocate: { attempt in
                {
                    self.locates.withLock { $0 += 1 }
                    let version = attempt.uuidString.lowercased()
                    let found = self.versions.withLock { $0[version] != nil }
                    return .init(response: {
                        try await self.runHook(self.beforeNextLocateAnswer)
                        guard found else {
                            throw ManagedCredentialVault.Failure.rejected("ResourceNotFoundException")
                        }
                        return .init(resource: resource.name, version: version, secretARN: arn)
                    }, cancel: {})
                }
            }
        }

        private func takeRefusal() -> Bool {
            refusesNextWrite.withLock { refuses in
                defer { refuses = false }
                return refuses
            }
        }

        private func runHook(_ next: borrowing Mutex<(@Sendable () async throws -> Void)?>) async throws {
            let hook = next.withLock { hook in
                defer { hook = nil }
                return hook
            }
            try await hook?()
        }

        func removeAll() {
            names.withLock { $0.removeAll() }
            versions.withLock { $0.removeAll() }
        }
    }

    static func provisioning(
        _ store: SecretStore, provider: Provider, on app: Application, generation: Int64 = 1
    ) throws -> InferenceProvisioning {
        try provisioning(generation: generation, on: app, vault: store.vault) {
            provider.reads.withLock { $0 += 1 }
            return Data(key.utf8)
        }
    }

    static func provisioning(
        generation: Int64,
        on app: Application,
        vault: @escaping @Sendable (UUID, CredentialEncryption) throws -> ManagedCredentialVault,
        readCredential: @escaping InferenceProvisioning.ReadCredential
    ) throws -> InferenceProvisioning {
        let configuration = try configuration(routeJSON(teams: [lab], generation: generation))
        let registration = try InferenceProvisioning.RouteRegistration(try #require(configuration.routes.first))
        let encryption = configuration.encryption
        let route = InferenceConnectionService.Route(
            generation: generation,
            revision: registration.revision,
            evidenceSHA256: registration.evidenceSHA256,
            platformTeams: [lab],
            platformCredentialVault: { credentialID in try vault(credentialID, encryption) }
        )
        return try InferenceProvisioning(
            allowances: [],
            routes: [registration],
            service: InferenceConnectionService(database: app.db, authorization: AuthorizationService(), routes: [Data("gateway".utf8): route]),
            readCredential: readCredential,
            access: .deploymentProvisioning(configuration: nil, environment: provisioningEnvironment),
            longestWrite: .zero
        )
    }

    @Test
    func aLostFirstWriteResponseIsRecoveredOnTheNextRun() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            store.lostResponses.withLock { $0 = 1 }
            let first = try await Self.provisioning(store, provider: provider, on: app).run()
            #expect(first.credentials == [.unconfirmed])
            let second = try await Self.provisioning(store, provider: provider, on: app).run()
            #expect(second.credentials == [.recovered])
            #expect(second.assignments == 1)
            #expect(second.defaultSelected)
            #expect(store.locates.withLock { $0 } == 1)
            #expect(store.versions.withLock { $0.count } == 1)
            #expect(provider.reads.withLock { $0 } == 1)
            let credential = InferenceProvisioning.credentialID(routeID: "gateway", generation: 1)
            let arns = try await Self.strings("secret_arn", on: app, """
                SELECT secret_arn FROM integration_credential_versions WHERE credential_id = \(bind: credential) AND state = 'active'
                """)
            #expect(arns.count == 1 && arns.allSatisfy { $0.hasSuffix("-AbCdEf") })
        }
    }

    @Test
    func aFirstWriteThatReachedNoSecretStaysUnconfirmed() async throws {
        try await Self.withApp { app in
            let store = SecretStore()
            let provider = Provider()
            store.lostResponses.withLock { $0 = 1 }
            _ = try await Self.provisioning(store, provider: provider, on: app).run()
            store.removeAll()
            let second = try await Self.provisioning(store, provider: provider, on: app).run()
            #expect(second.credentials == [.unconfirmed])
            // Only the second lookup, after the longest write, is final.
            #expect(store.locates.withLock { $0 } == 2)
            #expect(store.versions.withLock { $0.isEmpty })
            #expect(provider.reads.withLock { $0 } == 1)
        }
    }

    /// The name of a credential derives from its route, so a new database asks for the name that an earlier one created.
    @Test
    func aNewDatabaseIsRefusedUntilTheCredentialOfTheEarlierOneIsDeleted() async throws {
        let store = SecretStore()
        let provider = Provider()
        try await Self.withApp { app in
            let first = try await Self.provisioning(store, provider: provider, on: app).run()
            #expect(first.credentials == [.imported])
        }
        try await Self.withApp { app in
            let refused = try await Self.provisioning(store, provider: provider, on: app).run()
            #expect(refused.credentials == [.refused("ResourceExistsException")])
            #expect(store.versions.withLock { $0.count } == 1)
            store.removeAll()
            let repeated = try await Self.provisioning(store, provider: provider, on: app).run()
            #expect(repeated.credentials == [.imported])
        }
    }

    @Test
    func theAWSSourceReadsTheCurrentStringValue() async throws {
        let secret = try ManagedCredentialVault.AWSSecret(region: "us-west-2", name: "inference-provider-key", accountID: "123456789012")
        let requests = Mutex<[String]>([])
        let signer: ManagedCredentialVault.MakeAWSSigner = {
            AWSClient(
                credentialProvider: .static(accessKeyId: "fixture-access", secretAccessKey: "fixture-key", sessionToken: "fixture-session"),
                retryPolicy: .noRetry
            )
        }
        func reply(_ body: String) -> ManagedCredentialVault.PrepareAWSSubmission {
            { url, headers, request in
                requests.withLock { $0.append((headers.first(name: "X-Amz-Target") ?? "") + " " + String(buffer: request)) }
                #expect(url.absoluteString == "https://secretsmanager.us-west-2.amazonaws.com/")
                return { .init(response: { Data(body.utf8) }, cancel: {}) }
            }
        }
        let arn = "arn:aws:secretsmanager:us-west-2:123456789012:secret:inference-provider-key-AbCdEf"
        let value = try await ManagedCredentialVault.awsCurrentSecretString(
            secret, makeSigner: signer, prepareSubmission: reply(#"{"ARN":"\#(arn)","Name":"inference-provider-key","SecretString":"\#(Self.key)","VersionId":"v"}"#)
        )
        #expect(value == Data(Self.key.utf8))
        #expect(requests.withLock { $0 } == [#"secretsmanager.GetSecretValue {"SecretId":"inference-provider-key"}"#])
        let foreignAccount = arn.replacingOccurrences(of: "123456789012", with: "123456789013")
        let foreignRegion = arn.replacingOccurrences(of: "us-west-2", with: "us-east-1")
        for body in [
            #"{"ARN":"arn:aws:secretsmanager:us-west-2:123456789012:secret:other-AbCdEf","Name":"inference-provider-key","SecretString":"k"}"#,
            #"{"ARN":"\#(foreignAccount)","Name":"inference-provider-key","SecretString":"k"}"#,
            #"{"ARN":"\#(foreignRegion)","Name":"inference-provider-key","SecretString":"k"}"#,
            #"{"ARN":"\#(arn)","Name":"inference-provider-key","SecretBinary":"aw=="}"#,
            #"{"ARN":"\#(arn)","Name":"other","SecretString":"k"}"#
        ] {
            await #expect(throws: ManagedCredentialVault.Failure.self) {
                try await ManagedCredentialVault.awsCurrentSecretString(secret, makeSigner: signer, prepareSubmission: reply(body))
            }
        }
    }

    @Test
    func refusalsNameOnlyTheErrorType() {
        #expect(ManagedCredentialVault.awsErrorCode(Data(#"{"__type":"com.amazonaws#ResourceExistsException","message":"x"}"#.utf8))
            == "ResourceExistsException")
        #expect(ManagedCredentialVault.awsErrorCode(Data(#"{"__type":"InvalidRequestException"}"#.utf8)) == "InvalidRequestException")
        #expect(ManagedCredentialVault.awsErrorCode(Data(#"{"__type":"secret value here"}"#.utf8)) == "refused")
        #expect(ManagedCredentialVault.awsErrorCode(Data("not json".utf8)) == "refused")
    }
}
