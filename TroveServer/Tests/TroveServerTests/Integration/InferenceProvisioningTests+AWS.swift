// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import NIOCore
import NIOHTTP1
import SotoCore
import Synchronization
import Testing
@testable import TroveServer
import Vapor


/// The command with the AWS vault: its requests, the answers of Secrets Manager and the settings that it refuses.
extension InferenceProvisioningTests {
    /// Answers the signed requests of the AWS vault for one secret like AWS Secrets Manager.
    final class SecretsManagerStandIn: Sendable {
        static let account = "123456789012"

        let versions = Mutex<[String: String]>([:])
        /// The operation of each request with the kind of its secret identifier, or an unknown identifier itself.
        let requests = Mutex<[String]>([])
        /// The status and body with which the next request is answered instead; a write is stored first after a 5xx.
        let nextAnswer = Mutex<(HTTPResponseStatus, String)?>(nil)
        /// The account in the ARN of each receipt.
        let receiptAccount = Mutex(SecretsManagerStandIn.account)

        private static func arn(of name: String, account: String) -> String {
            "arn:aws:secretsmanager:us-west-2:\(account):secret:\(name)-AbCdEf"
        }

        func vault(for credentialID: UUID, encryption: CredentialEncryption) throws -> ManagedCredentialVault {
            let secret = try ManagedCredentialVault.AWSSecret(
                region: "us-west-2", name: "trove-test-inference-platform-\(credentialID.uuidString.lowercased())", accountID: Self.account
            )
            return ManagedCredentialVault(awsSecret: secret, encryption: encryption) {
                AWSClient(
                    credentialProvider: .static(accessKeyId: "fixture-access", secretAccessKey: "fixture-key", sessionToken: "fixture-session"),
                    retryPolicy: .noRetry
                )
            } prepareSubmission: { _, headers, body in
                let operation = (headers.first(name: "X-Amz-Target") ?? "").replacingOccurrences(of: "secretsmanager.", with: "")
                let request = try JSONDecoder().decode([String: String].self, from: Data(body.readableBytesView))
                return {
                    .init(response: { try self.answer(operation, request, name: secret.name) }, cancel: {})
                }
            }
        }

        private func answer(_ operation: String, _ request: [String: String], name: String) throws -> Data {
            let identifier = try #require(request["Name"] ?? request["SecretId"])
            let kind = switch identifier {
            case name: "name"
            case Self.arn(of: name, account: Self.account): "ARN"
            default: identifier
            }
            requests.withLock { $0.append("\(operation) by \(kind)") }
            let answer = nextAnswer.withLock { answer in
                defer { answer = nil }
                return answer
            }
            let written = request["ClientRequestToken"]
            if let written, answer.map({ $0.0.code >= 500 }) ?? true {
                let binary = try #require(request["SecretBinary"])
                let sealed = try #require(Data(base64Encoded: binary))
                #expect(!sealed.contains(Data(InferenceProvisioningTests.key.utf8)))
                versions.withLock { $0[written] = binary }
            }
            if let (status, body) = answer {
                return try ManagedCredentialVault.awsResponseBody(status: status, body: ByteBuffer(string: body))
            }
            let version = try #require(written ?? request["VersionId"])
            let account = receiptAccount.withLock { $0 }
            var receipt = [
                "ARN": Self.arn(of: name, account: account), "Name": name, "VersionId": version
            ]
            if operation == "GetSecretValue" {
                let stored = versions.withLock { $0[version] }
                let binary: String = try #require(stored)
                receipt["SecretBinary"] = binary
            }
            return try JSONEncoder().encode(receipt)
        }
    }

    private static func provisioning(_ aws: SecretsManagerStandIn, on app: Application) throws -> InferenceProvisioning {
        try provisioning(generation: 1, on: app, vault: aws.vault) { Data(key.utf8) }
    }

    @Test
    func aServerErrorOfSecretsManagerLeavesTheWriteToRecovery() async throws {
        try await Self.withApp { app in
            let aws = SecretsManagerStandIn()
            aws.nextAnswer.withLock { $0 = (.internalServerError, #"{"__type":"InternalServiceError"}"#) }
            let report = try await Self.provisioning(aws, on: app).run()
            #expect(report.credentials == [.unconfirmed])

            // A receipt from another account is not the credential's secret: nothing is recorded or assigned.
            aws.receiptAccount.withLock { $0 = "123456789013" }
            await #expect(throws: ManagedCredentialVault.Failure.unavailable) { try await Self.provisioning(aws, on: app).run() }
            let states = try await Self.strings("state", on: app, "SELECT state FROM integration_credential_versions")
            #expect(states == ["uncertain"])
            let identifiers = try await Self.strings("id", on: app, "SELECT id FROM integration_credential_assignments")
            #expect(identifiers.isEmpty)

            aws.receiptAccount.withLock { $0 = SecretsManagerStandIn.account }
            let repeated = try await Self.provisioning(aws, on: app).run()
            #expect(repeated.credentials == [.recovered])
            #expect(aws.versions.withLock { $0.count } == 1)
            // Recovery locates the version by the secret's name and reads it by the ARN of the receipt.
            #expect(aws.requests.withLock { $0 } == [
                "CreateSecret by name", "GetSecretValue by name", "GetSecretValue by name", "GetSecretValue by ARN"
            ])
        }
    }

    @Test(arguments: ["ThrottlingException", "AccessDeniedException"])
    func aRefusedLookupLeavesTheWriteToTheNextRun(code: String) async throws {
        try await Self.withApp { app in
            let aws = SecretsManagerStandIn()
            aws.nextAnswer.withLock { $0 = (.internalServerError, #"{"__type":"InternalServiceError"}"#) }
            let report = try await Self.provisioning(aws, on: app).run()
            #expect(report.credentials == [.unconfirmed])

            aws.nextAnswer.withLock { $0 = (.badRequest, #"{"__type":"\#(code)"}"#) }
            await #expect(throws: ManagedCredentialVault.Failure.rejected(code)) { try await Self.provisioning(aws, on: app).run() }
            let states = try await Self.strings("state", on: app, "SELECT state FROM integration_credential_versions")
            #expect(states == ["uncertain"])
            let repeated = try await Self.provisioning(aws, on: app).run()
            #expect(repeated.credentials == [.recovered])
        }
    }

    @Test
    func aRequestThatSecretsManagerRefusesIsWrittenAgain() async throws {
        try await Self.withApp { app in
            let aws = SecretsManagerStandIn()
            aws.nextAnswer.withLock {
                $0 = (.badRequest, #"{"__type":"AccessDeniedException","Message":"User: arn:aws:sts::123456789012:assumed-role/other"}"#)
            }
            let refused = try await Self.provisioning(aws, on: app).run()
            #expect(refused == .init(registrations: [.registered], credentials: [.refused("AccessDeniedException")]))
            let report = try await Self.provisioning(aws, on: app).run()
            #expect(report.credentials == [.imported])
            #expect(aws.requests.withLock { $0 } == ["CreateSecret by name", "CreateSecret by name"])
            let states = try await Self.strings("state", on: app, """
                SELECT state FROM integration_credential_versions ORDER BY state
                """)
            #expect(states == ["aborted", "active"])
        }
    }

    @Test
    func theCredentialSourceRequiresTheWorkloadRoleAndAKnownRegion() async throws {
        let workload = [
            "AWS_ROLE_ARN": "arn:aws:iam::123456789012:role/fixture", "AWS_WEB_IDENTITY_TOKEN_FILE": "/synthetic/projected-token",
            "INFERENCE_CREDENTIAL_SOURCE": "aws-secrets-manager/us-west-2/inference-provider-key"
        ]
        let app = try await TestApp.makeApplication()
        do {
            let unset = try InferenceCredentialSource.configured(application: app, environment: [:])
            #expect(unset == nil)
            let configured = try InferenceCredentialSource.configured(application: app, environment: workload)
            #expect(configured != nil)
            for change in [
                ["AWS_ROLE_ARN": ""], ["AWS_ROLE_ARN": "arn:aws:iam::123456789012:user/fixture"],
                ["AWS_ROLE_ARN": "arn:aws:sts::123456789012:assumed-role/fixture/session"], ["AWS_ROLE_ARN": "arn:aws:iam::1234:role/fixture"],
                ["AWS_ROLE_ARN": "arn:aws-cn:iam::123456789012:role/fixture"], ["AWS_WEB_IDENTITY_TOKEN_FILE": "relative-token"],
                ["AWS_ENDPOINT_URL": "https://unexpected.example"],
                ["INFERENCE_CREDENTIAL_SOURCE": "aws-secrets-manager/us-west-200/inference-provider-key"],
                ["INFERENCE_CREDENTIAL_SOURCE": "aws-secrets-manager/us-west-2/"],
                ["INFERENCE_CREDENTIAL_SOURCE": "aws-secrets-manager/us-west-2/nested/inference-provider-key"],
                ["INFERENCE_CREDENTIAL_SOURCE": Self.key]
            ] {
                #expect(throws: InferenceCredentialSource.Failure.invalidConfiguration, "\(change)") {
                    try InferenceCredentialSource.configured(application: app, environment: workload.merging(change) { _, new in new })
                }
            }
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}
