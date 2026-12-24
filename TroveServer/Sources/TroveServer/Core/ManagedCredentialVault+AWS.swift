// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1
import SotoSecretsManager
import SotoSTS
import Synchronization


extension ManagedCredentialVault {
    typealias MakeAWSSigner = @Sendable () throws -> AWSClient
    typealias PrepareAWSSubmission = @Sendable (URL, HTTPHeaders, ByteBuffer) throws -> Start<Data>

    struct AWSSecret: Sendable {
        let resource: Resource
        let name: String
        let region: Region
        let partition: String
        let accountID: String
        let endpoint: URL

        init(region: String, name: String, accountID: String) throws {
            let resource = try Resource(awsRegion: region, secretName: name)
            guard let awsRegion = Region(awsRegionName: region), Self.isAccountID(accountID),
                  let endpoint = URL(string: "https://secretsmanager.\(region).\(awsRegion.partition.dnsSuffix)/") else {
                throw Failure.invalidConfiguration
            }
            self.resource = resource
            self.name = name
            self.region = awsRegion
            // Soto's partition raw values omit the hyphens used in AWS ARNs.
            switch awsRegion.partition {
            case .aws: partition = "aws"
            case .awscn: partition = "aws-cn"
            case .awsusgov: partition = "aws-us-gov"
            default: throw Failure.invalidConfiguration
            }
            self.accountID = accountID
            self.endpoint = endpoint
        }

        init(region: String, name: String, environment: [String: String]) throws {
            guard AWSWorkloadIdentity.usesManagedEndpoints(in: environment),
                  environment["AWS_ENDPOINT_URL_SECRETS_MANAGER"] == nil,
                  environment["AWS_ENDPOINT_URL_SECRETSMANAGER"] == nil,
                  let role = environment["AWS_ROLE_ARN"],
                  let tokenFile = environment["AWS_WEB_IDENTITY_TOKEN_FILE"], tokenFile.hasPrefix("/") else {
                throw Failure.invalidConfiguration
            }
            let parts = role.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 6, parts[0] == "arn", parts[2] == "iam", parts[3].isEmpty,
                  parts[5].hasPrefix("role/"), parts[5].count > "role/".count else { throw Failure.invalidConfiguration }
            try self.init(region: region, name: name, accountID: String(parts[4]))
            guard parts[1] == partition else { throw Failure.invalidConfiguration }
        }

        private static func isAccountID(_ value: String) -> Bool {
            value.utf8.count == 12 && value.utf8.allSatisfy { (48...57).contains($0) }
        }

        func ownsARN(_ arn: String) -> Bool {
            let prefix = "arn:\(partition):secretsmanager:\(region.rawValue):\(accountID):secret:\(name)-"
            guard arn.utf8.starts(with: prefix.utf8) else {
                return false
            }
            let suffix = arn.utf8.dropFirst(prefix.utf8.count)
            return suffix.count == 6 && suffix.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
        }
    }

    private struct BoundedAWSHTTPClient: AWSHTTPClient {
        let client: HTTPClient
        let host: String

        func execute(request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger) async throws -> AWSHTTPResponse {
            guard request.method == .POST, request.url.scheme == "https", request.url.host == host,
                  request.url.port == nil, request.url.user == nil, request.url.password == nil,
                  request.url.path == "/", request.url.query == nil, request.url.fragment == nil else {
                throw Failure.invalidConfiguration
            }
            let body = try await request.body.collect(upTo: 65_536)
            let prepared = try HTTPClient.Request(
                url: request.url.absoluteString, method: .POST, headers: request.headers, body: .byteBuffer(body)
            )
            try Task.checkCancellation()
            let deadline = NIODeadline.now() + min(timeout, .seconds(10))
            let exchange = HostedAuthoringHTTPExchange.start(
                request: prepared, client: client, deadline: deadline, maximumResponseBytes: 32_768
            )
            let response = try await exchange.response()
            guard NIODeadline.now() < deadline else { throw Failure.unavailable }
            return .init(status: response.status, headers: response.headers, body: .init(buffer: response.body ?? ByteBuffer()))
        }
    }

    private struct AWSVersionReceipt: Decodable {
        enum CodingKeys: String, CodingKey {
            case arn = "ARN"
            case name = "Name"
            case version = "VersionId"
        }

        let arn: String
        let name: String
        let version: String
    }

    private struct AWSError: Decodable {
        enum CodingKeys: String, CodingKey {
            case type = "__type"
        }

        let type: String
    }

    init(
        awsSecret: AWSSecret,
        encryption: CredentialEncryption,
        makeSigner: @escaping MakeAWSSigner,
        prepareSubmission: @escaping PrepareAWSSubmission
    ) {
        self.init(
            resource: awsSecret.resource,
            encryption: encryption,
            prepareWrite: Self.awsWrite(awsSecret, makeSigner: makeSigner, prepareSubmission: prepareSubmission),
            prepareRead: Self.awsRead(awsSecret, makeSigner: makeSigner, prepareSubmission: prepareSubmission),
            prepareLocate: Self.awsLocate(awsSecret, makeSigner: makeSigner, prepareSubmission: prepareSubmission)
        )
    }

    /// Creates a vault for one configured secret name using the site's bounded HTTP client.
    static func awsVault(
        secret: AWSSecret, encryption: CredentialEncryption, httpClient: HTTPClient
    ) -> Self {
        let (makeSigner, prepareSubmission) = awsTransport(secret: secret, httpClient: httpClient)
        return Self(awsSecret: secret, encryption: encryption, makeSigner: makeSigner, prepareSubmission: prepareSubmission)
    }

    /// Reads the current string value of a secret that an operator wrote, such as a provider key that the deployment
    /// imports into a vault. The value is returned to the caller only; nothing logs it.
    static func awsCurrentSecretString(_ secret: AWSSecret, httpClient: HTTPClient) async throws -> Data {
        let (makeSigner, prepareSubmission) = awsTransport(secret: secret, httpClient: httpClient)
        return try await awsCurrentSecretString(secret, makeSigner: makeSigner, prepareSubmission: prepareSubmission)
    }

    static func awsCurrentSecretString(
        _ secret: AWSSecret, makeSigner: @escaping MakeAWSSigner, prepareSubmission: @escaping PrepareAWSSubmission
    ) async throws -> Data {
        let input = SecretsManager.GetSecretValueRequest(secretId: secret.name)
        let start = try await prepareAWSRequest(
            "GetSecretValue", input: input, secret: secret, makeSigner: makeSigner, prepareSubmission: prepareSubmission
        )
        let pending = try start()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let value = try? decoder.decode(SecretsManager.GetSecretValueResponse.self, from: await pending.response()),
              value.name?.utf8.elementsEqual(secret.name.utf8) == true, let arn = value.arn, secret.ownsARN(arn),
              value.secretBinary == nil, let string = value.secretString else { throw Failure.unavailable }
        return Data(string.utf8)
    }


    /// The error type of a Secrets Manager error response without its namespace, such as `ResourceExistsException`,
    /// or `refused` when the body names none. Only letters and digits pass, so no value from the body leaks.
    static func awsErrorCode(_ body: Data) -> String {
        guard let type = try? JSONDecoder().decode(AWSError.self, from: body).type,
              let name = type.split(separator: "#").last, (1...64).contains(name.count),
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            return "refused"
        }
        return String(name)
    }

    /// The body of a successful Secrets Manager response. A 4xx answer refuses the request and changes nothing; after any
    /// other answer a write may have succeeded.
    static func awsResponseBody(status: HTTPResponseStatus, body: ByteBuffer?) throws -> Data {
        if (400...499).contains(status.code) {
            throw Failure.rejected(awsErrorCode(body.map { Data($0.readableBytesView) } ?? Data()))
        }
        guard status == .ok, let body else { throw Failure.unavailable }
        return Data(body.readableBytesView)
    }

    private static func awsTransport(secret: AWSSecret, httpClient: HTTPClient) -> (MakeAWSSigner, PrepareAWSSubmission) {
        let stsTransport = BoundedAWSHTTPClient(
            client: httpClient, host: "sts.\(secret.region.rawValue).\(secret.region.partition.dnsSuffix)"
        )
        let makeSigner: MakeAWSSigner = {
            // Soto's token-file provider reads the process environment when the signer is created.
            let workload = try AWSSecret(region: secret.region.rawValue, name: secret.name, environment: ProcessInfo.processInfo.environment)
            guard workload.accountID == secret.accountID else { throw Failure.invalidConfiguration }
            return AWSClient(
                credentialProvider: .stsWebIdentityTokenFile(region: secret.region, retryPolicy: .noRetry),
                retryPolicy: .noRetry,
                httpClient: stsTransport
            )
        }
        let prepareSubmission: PrepareAWSSubmission = { destination, headers, body in
            let request = try HTTPClient.Request(
                url: destination.absoluteString, method: .POST, headers: headers, body: .byteBuffer(body)
            )
            return {
                let deadline = NIODeadline.now() + .seconds(10)
                let exchange = HostedAuthoringHTTPExchange.start(
                    request: request, client: httpClient, deadline: deadline, maximumResponseBytes: 32_768
                )
                return .init(response: {
                    let response = try await exchange.response()
                    let body = try Self.awsResponseBody(status: response.status, body: response.body)
                    guard NIODeadline.now() < deadline else { throw Failure.unavailable }
                    return body
                }, cancel: { exchange.cancel() })
            }
        }
        return (makeSigner, prepareSubmission)
    }

    private static func awsWrite(
        _ awsSecret: AWSSecret, makeSigner: @escaping MakeAWSSigner, prepareSubmission: @escaping PrepareAWSSubmission
    ) -> PrepareWrite {
        { sealed, attempt, ownedARN in
            let version = attempt.uuidString.lowercased()
            let binary = AWSBase64Data.data(sealed)
            guard binary.base64count <= 16_384 else { throw Failure.unavailable }
            let operation: String
            let input: any Encodable
            if let ownedARN {
                guard awsSecret.ownsARN(ownedARN) else { throw Failure.unavailable }
                operation = "PutSecretValue"
                input = SecretsManager.PutSecretValueRequest(clientRequestToken: version, secretBinary: binary, secretId: ownedARN)
            } else {
                operation = "CreateSecret"
                input = SecretsManager.CreateSecretRequest(clientRequestToken: version, name: awsSecret.name, secretBinary: binary)
            }
            let start = try await Self.prepareAWSRequest(
                operation, input: input, secret: awsSecret, makeSigner: makeSigner, prepareSubmission: prepareSubmission
            )
            return {
                let pending = try start()
                return .init(response: {
                    try await Self.awsWriteReceipt(pending, version: version, secret: awsSecret, ownedARN: ownedARN)
                }, cancel: pending.cancel)
            }
        }
    }

    private static func awsRead(
        _ awsSecret: AWSSecret, makeSigner: @escaping MakeAWSSigner, prepareSubmission: @escaping PrepareAWSSubmission
    ) -> PrepareRead {
        { reference in
            guard let arn = reference.secretARN, awsSecret.ownsARN(arn),
                  let version = UUID(uuidString: reference.version), version.uuidString.lowercased() == reference.version else {
                throw Failure.unavailable
            }
            let input = SecretsManager.GetSecretValueRequest(secretId: arn, versionId: reference.version)
            let start = try await Self.prepareAWSRequest(
                "GetSecretValue", input: input, secret: awsSecret, makeSigner: makeSigner, prepareSubmission: prepareSubmission
            )
            return {
                let pending = try start()
                return .init(response: {
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .secondsSince1970
                    let value = try decoder.decode(SecretsManager.GetSecretValueResponse.self, from: await pending.response())
                    guard Reference.sameARN(value.arn, arn), value.name?.utf8.elementsEqual(awsSecret.name.utf8) == true,
                          value.versionId == reference.version,
                          value.secretString == nil, let binary = value.secretBinary, binary.base64count <= 16_384,
                          let bytes = binary.decoded() else { throw Failure.unavailable }
                    return Data(bytes)
                }, cancel: pending.cancel)
            }
        }
    }

    private static func awsLocate(
        _ awsSecret: AWSSecret, makeSigner: @escaping MakeAWSSigner, prepareSubmission: @escaping PrepareAWSSubmission
    ) -> PrepareLocate {
        { attempt in
            // A version's identifier is the client request token of the write that created it.
            let version = attempt.uuidString.lowercased()
            let input = SecretsManager.GetSecretValueRequest(secretId: awsSecret.name, versionId: version)
            let start = try await Self.prepareAWSRequest(
                "GetSecretValue", input: input, secret: awsSecret, makeSigner: makeSigner, prepareSubmission: prepareSubmission
            )
            return {
                let pending = try start()
                return .init(response: {
                    let receipt = try JSONDecoder().decode(AWSVersionReceipt.self, from: await pending.response())
                    guard receipt.name.utf8.elementsEqual(awsSecret.name.utf8), receipt.version == version,
                          awsSecret.ownsARN(receipt.arn) else { throw Failure.unavailable }
                    return .init(resource: awsSecret.resource.name, version: version, secretARN: receipt.arn)
                }, cancel: pending.cancel)
            }
        }
    }

    private static func awsWriteReceipt(
        _ pending: PendingResponse<Data>, version: String, secret: AWSSecret, ownedARN: String?
    ) async throws -> Reference {
        do {
            let receipt = try JSONDecoder().decode(AWSVersionReceipt.self, from: await pending.response())
            guard receipt.name.utf8.elementsEqual(secret.name.utf8), receipt.version == version, secret.ownsARN(receipt.arn),
                  ownedARN == nil || Reference.sameARN(receipt.arn, ownedARN) else { throw Failure.writeUnconfirmed }
            return .init(resource: secret.resource.name, version: version, secretARN: receipt.arn)
        } catch is CancellationError {
            throw CancellationError()
        } catch let Failure.rejected(code) {
            throw Failure.rejected(code)
        } catch {
            throw Failure.writeUnconfirmed
        }
    }

    private static func prepareAWSRequest(
        _ operation: String, input: some Encodable, secret: AWSSecret, makeSigner: MakeAWSSigner, prepareSubmission: PrepareAWSSubmission
    ) async throws -> Start<Data> {
        do {
            // Keep the signed buffer for the synchronous submission.
            let body = ByteBuffer(data: try JSONEncoder().encode(input))
            try Task.checkCancellation()
            // Soto can cache a failed or cancelled STS lookup. This signer belongs to one preparation.
            let signer = try makeSigner()
            let service = SecretsManager(client: signer, region: secret.region, endpoint: secret.endpoint.absoluteString)
            let headers: HTTPHeaders
            do {
                headers = try await service.signHeaders(
                    url: secret.endpoint,
                    httpMethod: .POST,
                    headers: ["Content-Type": "application/x-amz-json-1.1", "X-Amz-Target": "secretsmanager." + operation],
                    body: .init(buffer: body)
                )
            } catch {
                try? await signer.shutdown()
                throw error
            }
            try await signer.shutdown()
            try Task.checkCancellation()
            guard let token = headers.first(name: "x-amz-security-token"), !token.isEmpty else { throw Failure.unavailable }
            let start = try prepareSubmission(secret.endpoint, headers, body)
            let submitted = Mutex(false)
            return {
                try submitted.withLock {
                    try Task.checkCancellation()
                    guard !$0 else { throw Failure.unavailable }
                    $0 = true
                    return try start()
                }
            }
        } catch {
            try Task.checkCancellation()
            throw Failure.unavailable
        }
    }
}
