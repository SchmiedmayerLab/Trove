//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import AsyncHTTPClient
import Foundation
import NIOCore
import SotoS3
import SotoSTS
import Vapor


/// Uses the protected journal namespace in a bucket distinct from live artifacts. Its bucket policy must enforce
/// conditional creation and prohibit workload deletion, overwrites and history expiry before it can be used.
final class S3RecoveryJournalStore: RecoveryJournalStore, Sendable {
    private let client: AWSClient
    private let shutdownHTTPClient: @Sendable () async throws -> Void
    private let s3: S3
    private let configuration: S3RecoveryJournalConfiguration
    private let limits: RecoveryJournalLimits

    private var prefix: String { configuration.binding.prefix }

    convenience init(application: Application, configuration: S3RecoveryJournalConfiguration, limits: RecoveryJournalLimits = .standard) throws {
        try configuration.validateWorkload()
        guard limits.isValid else { throw RecoveryJournalError.wrongBinding }
        let outbound = try application.outboundTransport
        try outbound.validateEndpoint("https://\(configuration.s3Host)")
        try outbound.validateEndpoint("https://\(configuration.stsHost)")
        var httpConfiguration = application.http.client.configuration
        httpConfiguration.tlsConfiguration = outbound.tls
        httpConfiguration.redirectConfiguration = .disallow
        httpConfiguration.proxy = nil
        httpConfiguration.decompression = .disabled
        let httpClient = HTTPClient(
            eventLoopGroup: application.eventLoopGroup.next(),
            configuration: httpConfiguration,
            backgroundActivityLogger: AWSClient.loggingDisabled
        )
        try self.init(
            configuration: configuration,
            transport: httpClient,
            credentials: .stsWebIdentityTokenFile(region: configuration.region, retryPolicy: .noRetry),
            limits: limits,
            shutdownHTTPClient: { try await httpClient.shutdown() }
        )
    }

    /// The injected transport supports deterministic adapter verification. Production uses workload identity above.
    init(
        configuration: S3RecoveryJournalConfiguration,
        transport: any AWSHTTPClient,
        credentials: CredentialProviderFactory,
        limits: RecoveryJournalLimits = .standard,
        shutdownHTTPClient: @escaping @Sendable () async throws -> Void = {}
    ) throws {
        guard limits.isValid else { throw RecoveryJournalError.wrongBinding }
        let bounded = RecoveryJournalAWSHTTPClient(transport: transport, configuration: configuration)
        let client = AWSClient(credentialProvider: credentials, retryPolicy: .noRetry, httpClient: bounded)
        self.client = client
        self.shutdownHTTPClient = shutdownHTTPClient
        self.s3 = S3(client: client, region: configuration.region, endpoint: configuration.s3Endpoint, options: [.s3ForceVirtualHost])
        self.configuration = configuration
        self.limits = limits
    }

    private static func isConfirmedAbsence(_ error: S3ErrorType) -> Bool {
        guard error == .noSuchKey, let context = error.context, context.responseCode == .notFound,
              context.headers["x-amz-delete-marker"].isEmpty, context.headers["x-amz-version-id"].isEmpty,
              !context.additionalFields.keys.contains(where: {
                  let field = $0.lowercased().filter { $0.isLetter || $0.isNumber }
                  return ["deletemarker", "versionid", "xamzdeletemarker", "xamzversionid"].contains(field)
              }) else {
            return false
        }
        return ["x-amz-error-code", "x-amzn-errortype"].allSatisfy {
            let values = context.headers[$0]
            return values.isEmpty || values == ["NoSuchKey"]
        }
    }

    func createIfAbsent(key: String, bytes: Data) async throws {
        let recordKey = try requireJournalKey(key)
        try validateRecord(bytes, key: recordKey, currentWriter: true)
        do {
            _ = try await s3.putObject(.init(
                body: .init(bytes: bytes),
                bucket: configuration.bucket,
                checksumSHA256: RecoveryJournalEncoding.digest(bytes).base64EncodedString(),
                contentType: "application/json",
                expectedBucketOwner: configuration.expectedOwner,
                ifNoneMatch: "*",
                key: key,
                serverSideEncryption: .aes256
            ))
        } catch {
            // Only exact readback at this key can resolve an unsuccessful or ambiguous response.
            throw RecoveryJournalError.writeUnconfirmed
        }
    }

    func read(key: String) async throws -> Data? {
        let recordKey = try requireJournalKey(key)
        do {
            let response = try await s3.getObject(.init(
                bucket: configuration.bucket, checksumMode: .enabled, expectedBucketOwner: configuration.expectedOwner, key: key
            ))
            let limit = RecoveryJournalEncoding.maximumBytes
            guard response.deleteMarker != true, let length = response.contentLength, (0...Int64(limit)).contains(length),
                  (response.body.length ?? 0) <= limit else { throw RecoveryJournalError.invalidRecord }
            let body = try await response.body.collect(upTo: limit)
            guard body.readableBytes == Int(length) else { throw RecoveryJournalError.invalidRecord }
            let bytes = Data(body.readableBytesView)
            guard response.checksumSHA256 == RecoveryJournalEncoding.digest(bytes).base64EncodedString() else {
                throw RecoveryJournalError.invalidRecord
            }
            try validateRecord(bytes, key: recordKey, currentWriter: false)
            return bytes
        } catch let error as S3ErrorType where Self.isConfirmedAbsence(error) {
            return nil
        } catch let error as RecoveryJournalError {
            throw error
        } catch {
            throw RecoveryJournalError.storageUnavailable
        }
    }

    func keys(prefix: String) async throws -> [String] {
        guard prefix == self.prefix else { throw RecoveryJournalError.wrongBinding }
        var keys: [String] = []
        var tokens = Set<String>()
        var token: String?
        var pages = 0
        let pageSize = min(1_000, limits.maximumObjects)
        do {
            repeat {
                try Task.checkCancellation()
                guard pages < limits.maximumPages else { throw RecoveryJournalError.historyLimitExceeded }
                pages += 1
                let page = try await s3.listObjectsV2(.init(
                    bucket: configuration.bucket,
                    continuationToken: token,
                    expectedBucketOwner: configuration.expectedOwner,
                    maxKeys: pageSize,
                    prefix: prefix
                ))
                try append(page: page, token: token, pageSize: pageSize, to: &keys)
                token = nil
                if page.isTruncated == true {
                    guard let next = page.nextContinuationToken, (1...4_096).contains(next.utf8.count), tokens.insert(next).inserted,
                          !(page.contents ?? []).isEmpty else { throw RecoveryJournalError.incompleteHistory }
                    token = next
                } else if page.isTruncated != false || page.nextContinuationToken != nil {
                    throw RecoveryJournalError.incompleteHistory
                }
            } while token != nil
        } catch let error as RecoveryJournalError {
            throw error
        } catch {
            throw RecoveryJournalError.storageUnavailable
        }
        return keys
    }

    private func append(page: S3.ListObjectsV2Output, token: String?, pageSize: Int, to keys: inout [String]) throws {
        let objects = page.contents ?? []
        guard page.name == configuration.bucket, page.maxKeys == pageSize, page.continuationToken == token,
              page.prefix == prefix, page.keyCount == objects.count, objects.count <= pageSize,
              page.commonPrefixes?.isEmpty != false, page.delimiter == nil, page.startAfter == nil, page.encodingType == nil else {
            throw RecoveryJournalError.incompleteHistory
        }
        guard objects.count <= limits.maximumObjects - keys.count else { throw RecoveryJournalError.historyLimitExceeded }
        for object in objects {
            guard let key = object.key, RecoveryJournalRecordKey(key: key, prefix: prefix) != nil,
                  keys.last.map({ $0 < key }) ?? true else { throw RecoveryJournalError.incompleteHistory }
            keys.append(key)
        }
    }

    private func requireJournalKey(_ key: String) throws -> RecoveryJournalRecordKey {
        guard let recordKey = RecoveryJournalRecordKey(key: key, prefix: prefix) else { throw RecoveryJournalError.wrongBinding }
        return recordKey
    }

    private func validateRecord(_ bytes: Data, key: RecoveryJournalRecordKey, currentWriter: Bool) throws {
        let recordBinding: RecoveryJournalBinding
        switch key {
        case .reservation(let sequence):
            let record = try RecoveryJournalEncoding.decode(RecoveryJournalReservation.self, from: bytes)
            try record.validate()
            guard record.sequence == sequence else { throw RecoveryJournalError.wrongBinding }
            recordBinding = record.binding
        case .result(let sequence):
            let record = try RecoveryJournalEncoding.decode(RecoveryJournalResult.self, from: bytes)
            try record.validateEnvelope()
            guard record.sequence == sequence else { throw RecoveryJournalError.wrongBinding }
            recordBinding = record.binding
        }
        let binding = configuration.binding
        guard recordBinding.environmentID == binding.environmentID, recordBinding.datasetGeneration == binding.datasetGeneration,
              !currentWriter || recordBinding.writerEpoch == binding.writerEpoch else { throw RecoveryJournalError.wrongBinding }
    }

    func shutdown() async throws {
        do {
            try await client.shutdown()
        } catch {
            try? await shutdownHTTPClient()
            throw RecoveryJournalError.storageUnavailable
        }
        do {
            try await shutdownHTTPClient()
        } catch {
            throw RecoveryJournalError.storageUnavailable
        }
    }
}
