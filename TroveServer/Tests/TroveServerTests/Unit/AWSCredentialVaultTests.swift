// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Crypto
import Foundation
import NIOCore
import NIOHTTP1
import SotoSecretsManager
import SotoSTS
import Synchronization
import Testing
@testable import TroveServer


struct AWSCredentialVaultTests {
    private typealias Failure = ManagedCredentialVault.Failure

    private struct Request: Decodable {
        enum CodingKeys: String, CodingKey {
            case name = "Name"
            case secretID = "SecretId"
            case writeVersion = "ClientRequestToken"
            case readVersion = "VersionId"
            case stage = "VersionStage"
            case binary = "SecretBinary"
        }

        let name: String?
        let secretID: String?
        let writeVersion: String?
        let readVersion: String?
        let stage: String?
        let binary: String?
    }

    private struct RefuseNetwork: AWSHTTPClient {
        func execute(request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger) async throws -> AWSHTTPResponse {
            Issue.record("Unexpected SDK transport request")
            throw Failure.unavailable
        }
    }

    final class SecretTransport: Sendable {
        struct State {
            var payloads: [String: String] = [:]
            var prepared: [String] = []
            var operations: [String] = []
            var responses = 0
            var cancellations = 0
        }

        enum Reply: Sendable {
            case normal, missing, lostPut, wrongAccount, wrongARN, wrongVersion, kelvinARN, kelvinCreateARN
        }

        let state = Mutex(State())

        let reply: Reply
        let name: String
        let arn: String

        init(reply: Reply, name: String) {
            self.reply = reply
            self.name = name
            self.arn = "arn:aws:secretsmanager:us-west-2:123456789012:secret:\(name)-a1b2K3"
        }

        func prepare(destination: URL, headers: HTTPHeaders, body: ByteBuffer) throws -> ManagedCredentialVault.Start<Data> {
            let operation = try #require(headers.first(name: "x-amz-target"))
            let bytes = Data(body.readableBytesView)
            let input = try JSONDecoder().decode(Request.self, from: bytes)
            #expect(destination.absoluteString == "https://secretsmanager.us-west-2.amazonaws.com/")
            #expect(headers.first(name: "host") == destination.host)
            #expect(headers.first(name: "content-type") == "application/x-amz-json-1.1")
            #expect(headers.first(name: "x-amz-security-token") == "fixture-session")
            let authorization = try #require(headers.first(name: "authorization"))
            #expect(authorization.contains("/us-west-2/secretsmanager/aws4_request"))
            #expect(authorization.contains("SignedHeaders=content-type;host;x-amz-content-sha256;x-amz-date;x-amz-security-token;x-amz-target"))
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            #expect(headers.first(name: "x-amz-content-sha256") == hash)
            #expect(input.stage == nil)
            state.withLock { $0.prepared.append(operation) }

            return {
                self.state.withLock { $0.operations.append(operation) }
                return .init(response: {
                    try self.state.withLock {
                        $0.responses += 1
                        return try self.respond(operation, input: input, state: &$0)
                    }
                }, cancel: { self.state.withLock { $0.cancellations += 1 } })
            }
        }

        private func respond(_ operation: String, input: Request, state: inout State) throws -> Data {
            let version = try #require(input.writeVersion ?? input.readVersion)
            var response = ["Name": name, "ARN": arn, "VersionId": version]
            switch operation {
            case create:
                try #require(input.name == name && input.secretID == nil && input.readVersion == nil && state.payloads.isEmpty)
                let payload = try #require(input.binary)
                state.payloads[version] = payload
            case put:
                try #require(input.name == nil && input.secretID == arn && input.readVersion == nil)
                guard reply != .missing else { throw Failure.unavailable }
                try #require(!state.payloads.isEmpty)
                let payload = try #require(input.binary)
                state.payloads[version] = payload
                if reply == .lostPut { throw Failure.unavailable }
            case get:
                try #require(input.name == nil && input.secretID == arn && input.writeVersion == nil && input.binary == nil)
                let payload = try #require(state.payloads[version])
                response["SecretBinary"] = payload
            default:
                Issue.record("Unexpected secret operation")
                throw Failure.unavailable
            }
            modifyReceipt(for: operation, response: &response)
            return try JSONEncoder().encode(response)
        }

        private func modifyReceipt(for operation: String, response: inout [String: String]) {
            switch reply {
            case .normal, .missing: break
            case .wrongAccount: response["ARN"] = arn.replacingOccurrences(of: "123456789012", with: "123456789013")
            case .wrongARN where operation != create: response["ARN"] = arn.replacingOccurrences(of: "a1b2K3", with: "z9y8x7")
            case .kelvinARN where operation != create, .kelvinCreateARN where operation == create:
                response["ARN"] = arn.replacingOccurrences(of: "K", with: "\u{212A}")
            case .wrongVersion where operation != create: response["VersionId"] = UUID().uuidString.lowercased()
            default: break
            }
        }
    }

    private static let region = "us-west-2"
    private static let name = "trove-fixture"
    private static let arn = "arn:aws:secretsmanager:us-west-2:123456789012:secret:trove-fixture-a1b2K3"
    private static let kelvinARN = arn.replacingOccurrences(of: "K", with: "\u{212A}")
    private static let oldKey = Data("synthetic-old-key".utf8)
    private static let create = "secretsmanager.CreateSecret"
    private static let put = "secretsmanager.PutSecretValue"
    private static let get = "secretsmanager.GetSecretValue"

    private static func binding(_ keyID: String) -> Data {
        Data(("synthetic-aws-binding-" + keyID).utf8)
    }

    private static func withVault(
        reply: SecretTransport.Reply = .normal,
        name: String = name,
        beforeSigning: @escaping @Sendable () throws -> Void = {},
        makeSigner: @escaping ManagedCredentialVault.MakeAWSSigner = {
            AWSClient(
                credentialProvider: .static(accessKeyId: "fixture-access", secretAccessKey: "fixture-key", sessionToken: "fixture-session"),
                retryPolicy: .noRetry,
                httpClient: RefuseNetwork()
            )
        },
        perform: (ManagedCredentialVault, SecretTransport) async throws -> Void
    ) async throws {
        let transport = SecretTransport(reply: reply, name: name)
        let encryption = try CredentialEncryption(currentKeyID: "fixture", keys: ["fixture": SymmetricKey(size: .bits256)])
        let secret = try ManagedCredentialVault.AWSSecret(region: region, name: name, accountID: "123456789012")
        let vault = ManagedCredentialVault(
            awsSecret: secret,
            encryption: encryption,
            makeSigner: {
                try beforeSigning()
                return try makeSigner()
            },
            prepareSubmission: transport.prepare
        )
        try await perform(vault, transport)
    }

    private static func dispatch<Response: Sendable>(_ start: @escaping ManagedCredentialVault.Start<Response>) async throws -> Response {
        try await ManagedCredentialVault.dispatch(start) { submit in try submit() }
    }

    @Test
    func createThenRotateAndReadByOwnedARNAndExactVersion() async throws {
        try await Self.withVault { vault, transport in
            let initial = UUID()
            let prepare = try await vault.prepareAdd(Self.oldKey, attemptID: initial, authenticatedData: Self.binding)
            #expect(transport.state.withLock { $0.prepared } == [Self.create])
            let first = try await ManagedCredentialVault.dispatch(prepare) { submit in
                #expect(transport.state.withLock { $0.operations.isEmpty })
                try submit()
                #expect(transport.state.withLock { $0.operations } == [Self.create])
                #expect(transport.state.withLock { $0.responses } == 0)
            }
            #expect(first.secretARN == Self.arn && first.version == initial.uuidString.lowercased())
            await #expect(throws: Failure.unavailable) { try await Self.dispatch(prepare) }

            let replacement = UUID()
            let rotate = try await vault.prepareAdd(
                Data("synthetic-new-key".utf8), attemptID: replacement, ownedSecretARN: first.secretARN, authenticatedData: Self.binding
            )
            let second = try await Self.dispatch(rotate)
            #expect(second.secretARN == Self.arn && second.version == replacement.uuidString.lowercased())

            let resolved = try await vault.access(first, authenticatedData: Self.binding) { submit in try submit() }
            #expect(resolved == Self.oldKey)
            #expect(transport.state.withLock { $0.operations } == [Self.create, Self.put, Self.get])
        }
    }
}


extension AWSCredentialVaultTests {
    @Test
    func authorizationRefusalAndFailureAfterSubmission() async throws {
        try await Self.withVault { vault, transport in
            let prepare = try await vault.prepareAdd(Self.oldKey, attemptID: UUID(), authenticatedData: Self.binding)
            await #expect(throws: Failure.unavailable) {
                try await ManagedCredentialVault.dispatch(prepare) { _ in throw Failure.unavailable }
            }
            #expect(transport.state.withLock { $0.operations.isEmpty })

            await #expect(throws: Failure.unavailable) {
                try await ManagedCredentialVault.dispatch(prepare) { submit in
                    try submit()
                    throw Failure.unavailable
                }
            }
            #expect(transport.state.withLock { $0.operations } == [Self.create])
            #expect(transport.state.withLock { $0.responses } == 0)
            #expect(transport.state.withLock { $0.cancellations } == 1)
        }
    }

    @Test
    func missingOwnedSecretDoesNotCreateOrRetry() async throws {
        try await Self.withVault(reply: .missing) { vault, transport in
            let rotate = try await vault.prepareAdd(
                Self.oldKey, attemptID: UUID(), ownedSecretARN: Self.arn, authenticatedData: Self.binding
            )
            await #expect(throws: Failure.writeUnconfirmed) { try await Self.dispatch(rotate) }
            #expect(transport.state.withLock { $0.operations } == [Self.put])
        }
    }

    @Test
    func refusesAliasesAndForeignLocatorsBeforeSigning() async throws {
        try await Self.withVault { vault, transport in
            let invalid = [
                ManagedCredentialVault.Reference(resource: vault.resource.name, version: "AWSCURRENT", secretARN: Self.arn),
                .init(resource: vault.resource.name, version: UUID().uuidString.lowercased(), secretARN: Self.name),
                .init(resource: vault.resource.name, version: UUID().uuidString.lowercased(), secretARN: String(Self.arn.dropLast(7))),
                .init(resource: vault.resource.name, version: UUID().uuidString.lowercased(), secretARN: Self.kelvinARN),
                .init(resource: "other-resource", version: UUID().uuidString.lowercased(), secretARN: Self.arn)
            ]
            for reference in invalid {
                await #expect(throws: Failure.unavailable) {
                    try await vault.access(reference, authenticatedData: Self.binding) { _ in Issue.record("Unexpected authorization") }
                }
            }
            #expect(transport.state.withLock { $0.prepared.isEmpty })
        }
    }

    @Test(arguments: [SecretTransport.Reply.wrongAccount, .kelvinCreateARN])
    private func rejectsCreateReceiptOutsideConfiguredLocator(reply: SecretTransport.Reply) async throws {
        #expect(Self.kelvinARN == Self.arn)
        #expect(!Self.kelvinARN.utf8.elementsEqual(Self.arn.utf8))
        try await Self.withVault(reply: reply) { vault, transport in
            let prepare = try await vault.prepareAdd(Self.oldKey, attemptID: UUID(), authenticatedData: Self.binding)
            await #expect(throws: Failure.writeUnconfirmed) { try await Self.dispatch(prepare) }
            #expect(transport.state.withLock { $0.operations } == [Self.create])
        }
    }

    @Test(arguments: [SecretTransport.Reply.wrongARN, .wrongVersion, .kelvinARN])
    private func rejectsMismatchedPutAndGetReceipts(reply: SecretTransport.Reply) async throws {
        try await Self.withVault(reply: reply) { vault, transport in
            let prepare = try await vault.prepareAdd(Self.oldKey, attemptID: UUID(), authenticatedData: Self.binding)
            let first = try await Self.dispatch(prepare)
            let rotate = try await vault.prepareAdd(
                Self.oldKey, attemptID: UUID(), ownedSecretARN: first.secretARN, authenticatedData: Self.binding
            )
            await #expect(throws: Failure.writeUnconfirmed) { try await Self.dispatch(rotate) }
            await #expect(throws: Failure.unavailable) {
                try await vault.access(first, authenticatedData: Self.binding) { submit in try submit() }
            }
            #expect(transport.state.withLock { $0.operations } == [Self.create, Self.put, Self.get])
        }
    }

    @Test
    func workloadIdentityRejectsEndpointOverrides() throws {
        let environment = ["AWS_ROLE_ARN": "arn:aws:iam::123456789012:role/trove", "AWS_WEB_IDENTITY_TOKEN_FILE": "/fixture"]
        let secret = try ManagedCredentialVault.AWSSecret(region: Self.region, name: Self.name, environment: environment)
        #expect(secret.ownsARN(Self.arn))
        for key in ["AWS_ENDPOINT_URL", "AWS_ENDPOINT_URL_STS", "AWS_ENDPOINT_URL_SECRETS_MANAGER", "AWS_ENDPOINT_URL_SECRETSMANAGER"] {
            var override = environment
            override[key] = "https://override.invalid/"
            #expect(throws: Failure.invalidConfiguration) {
                try ManagedCredentialVault.AWSSecret(region: Self.region, name: Self.name, environment: override)
            }
        }
    }
}


extension AWSCredentialVaultTests {
    private final class STSTransport: AWSHTTPClient {
        enum FirstLookup: Sendable {
            case failure, cancellation
        }

        let firstLookup: FirstLookup
        let calls = Mutex(0)
        let firstStarted = AsyncStream<Void>.makeStream()

        init(firstLookup: FirstLookup) {
            self.firstLookup = firstLookup
        }

        func execute(request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger) async throws -> AWSHTTPResponse {
            #expect(request.url.host == "sts.us-west-2.amazonaws.com")
            #expect(request.method == .POST)
            let call = calls.withLock {
                $0 += 1
                return $0
            }
            if call == 1 {
                firstStarted.continuation.yield(())
                firstStarted.continuation.finish()
                if firstLookup == .cancellation {
                    try await Task.sleep(for: .seconds(5))
                    Issue.record("The first STS lookup should have been cancelled")
                }
                throw Failure.unavailable
            }
            let response = """
                <AssumeRoleWithWebIdentityResponse>
                  <AssumeRoleWithWebIdentityResult>
                    <Credentials>
                      <AccessKeyId>fixture-access</AccessKeyId>
                      <SecretAccessKey>fixture-key</SecretAccessKey>
                      <SessionToken>fixture-session</SessionToken>
                      <Expiration>2099-01-01T00:00:00Z</Expiration>
                    </Credentials>
                  </AssumeRoleWithWebIdentityResult>
                </AssumeRoleWithWebIdentityResponse>
                """
            return .init(status: .ok, headers: [:], body: .init(buffer: ByteBuffer(string: response)))
        }
    }

    @Test
    func rejectsUnknownRegionBeforeConstructingEndpoint() {
        let unknownRegion = "us-west-200"
        let environment = ["AWS_ROLE_ARN": "arn:aws:iam::123456789012:role/trove", "AWS_WEB_IDENTITY_TOKEN_FILE": "/fixture"]
        #expect(throws: Failure.invalidConfiguration) {
            try ManagedCredentialVault.AWSSecret(region: unknownRegion, name: Self.name, accountID: "123456789012")
        }
        #expect(throws: Failure.invalidConfiguration) {
            try ManagedCredentialVault.AWSSecret(region: unknownRegion, name: Self.name, environment: environment)
        }
    }

    @Test(arguments: [STSTransport.FirstLookup.failure, .cancellation])
    private func independentOperationSurvivesFirstSTSLookup(firstLookup: STSTransport.FirstLookup) async throws {
        let sts = STSTransport(firstLookup: firstLookup)
        try await Self.withVault(makeSigner: {
            AWSClient(
                credentialProvider: .stsWebIdentity(region: .uswest2, retryPolicy: .noRetry) {
                    .init(roleArn: "arn:aws:iam::123456789012:role/trove", roleSessionName: "fixture", webIdentityToken: "fixture-token")
                },
                retryPolicy: .noRetry,
                httpClient: sts
            )
        }) { vault, transport in
            let abandonedID = UUID()
            let abandoned = Task {
                defer { sts.firstStarted.continuation.finish() }
                return try await vault.prepareAdd(Self.oldKey, attemptID: abandonedID, authenticatedData: Self.binding)
            }
            if firstLookup == .cancellation {
                var started = sts.firstStarted.stream.makeAsyncIterator()
                _ = await started.next()
                abandoned.cancel()
                await #expect(throws: CancellationError.self) { try await abandoned.value }
            } else {
                await #expect(throws: Failure.unavailable) { try await abandoned.value }
            }
            #expect(sts.calls.withLock { $0 } == 1)
            #expect(transport.state.withLock { $0.prepared.isEmpty && $0.operations.isEmpty })

            let nextID = UUID()
            let next = try await vault.prepareAdd(Self.oldKey, attemptID: nextID, authenticatedData: Self.binding)
            let reference = try await ManagedCredentialVault.dispatch(next) { submit in
                #expect(transport.state.withLock { $0.operations.isEmpty })
                try submit()
            }
            #expect(reference.version == nextID.uuidString.lowercased())
            #expect(sts.calls.withLock { $0 } == 2)
            #expect(transport.state.withLock { $0.prepared } == [Self.create])
            #expect(transport.state.withLock { $0.operations } == [Self.create])
            #expect(transport.state.withLock { Array($0.payloads.keys) } == [nextID.uuidString.lowercased()])
        }
    }
}


extension AWSCredentialVaultTests {
    private static let teamNamespace = "trove-fixture-team"

    static func withTeamVault(
        reply: SecretTransport.Reply = .normal,
        groupID: UUID = UUID(),
        connectionID: UUID = UUID(),
        beforeSigning: @escaping @Sendable () throws -> Void = {},
        perform: (AWSTeamCredentialVault, ManagedInferenceCredentialStore.Context, SecretTransport) async throws -> Void
    ) async throws {
        let name = try AWSTeamCredentialVault.secretName(namespace: teamNamespace, groupID: groupID, connectionID: connectionID)
        try await withVault(reply: reply, name: name, beforeSigning: beforeSigning) { vault, transport in
            let secret = try ManagedCredentialVault.AWSSecret(region: region, name: name, accountID: "123456789012")
            let team = try AWSTeamCredentialVault(
                secret: secret, vault: vault, namespace: teamNamespace, groupID: groupID, connectionID: connectionID
            )
            try await perform(team, .init(groupID: groupID, connectionID: connectionID, credentialRevision: UUID()), transport)
        }
    }

    @Test
    func teamVaultUsesExactReceiptAndConnectionEncryptionContext() async throws {
        try await Self.withTeamVault { team, first, transport in
            let receipt = try await Self.dispatch(try await team.prepareAdd(Self.oldKey, context: first, ownedARN: nil))
            #expect(receipt == .init(arn: transport.arn, version: first.credentialRevision.uuidString.lowercased()))
            let second = ManagedInferenceCredentialStore.Context(
                groupID: first.groupID, connectionID: first.connectionID, credentialRevision: UUID()
            )
            let replacement = try await Self.dispatch(try await team.prepareAdd(Self.oldKey, context: second, ownedARN: receipt.arn))
            #expect(replacement.arn == receipt.arn && replacement.version != receipt.version)
            #expect(try await team.access(receipt, context: first) { submit in try submit() } == Self.oldKey)
            await #expect(throws: Failure.unavailable) {
                try await team.access(receipt, context: second) { _ in Issue.record("Wrong revision reached authorization") }
            }

            transport.state.withLock { $0.payloads[replacement.version] = $0.payloads[receipt.version] }
            await #expect(throws: Failure.unavailable) {
                try await team.access(replacement, context: second) { submit in try submit() }
            }
            #expect(transport.state.withLock { $0.operations } == [Self.create, Self.put, Self.get, Self.get])
        }
    }

    @Test
    func teamVaultRejectsForeignGroupConnectionAndPlatformARNBeforePreparing() async throws {
        try await Self.withTeamVault { team, context, transport in
            let foreignGroup = ManagedInferenceCredentialStore.Context(
                groupID: UUID(), connectionID: context.connectionID, credentialRevision: context.credentialRevision
            )
            let foreignConnection = ManagedInferenceCredentialStore.Context(
                groupID: context.groupID, connectionID: UUID(), credentialRevision: context.credentialRevision
            )
            for foreign in [foreignGroup, foreignConnection] {
                await #expect(throws: Failure.unavailable) {
                    _ = try await team.prepareAdd(Self.oldKey, context: foreign, ownedARN: transport.arn)
                }
            }
            let platformName = "trove-fixture-platform-\(context.connectionID.uuidString.lowercased())"
            let platformARN = transport.arn.replacingOccurrences(of: transport.name, with: platformName)
            await #expect(throws: Failure.unavailable) {
                _ = try await team.prepareAdd(Self.oldKey, context: context, ownedARN: platformARN)
            }
            #expect(transport.state.withLock { $0.prepared.isEmpty })
        }
    }

    @Test
    func teamVaultMissingOwnedSecretNeverCreatesOnRotation() async throws {
        try await Self.withTeamVault(reply: .missing) { team, context, transport in
            let start = try await team.prepareAdd(Self.oldKey, context: context, ownedARN: transport.arn)
            await #expect(throws: Failure.writeUnconfirmed) { try await Self.dispatch(start) }
            #expect(transport.state.withLock { $0.operations } == [Self.put])
        }
    }
}
