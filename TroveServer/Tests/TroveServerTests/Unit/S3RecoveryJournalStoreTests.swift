//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import NIOCore
import NIOHTTP1
import SotoS3
import Testing
@testable import TroveServer


private actor JournalHTTPFixture: AWSHTTPClient {
    enum Reply: Sendable {
        case response(AWSHTTPResponse)
        case missingErrorContext
    }

    struct Call: Sendable {
        let host: String?
        let method: HTTPMethod
        let owner: [String]
        let precondition: [String]
    }

    private var replies: [Reply]
    private(set) var calls: [Call] = []

    init(_ replies: [Reply]) {
        self.replies = replies
    }

    func execute(request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger) async throws -> AWSHTTPResponse {
        calls.append(.init(
            host: request.url.host,
            method: request.method,
            owner: request.headers["x-amz-expected-bucket-owner"],
            precondition: request.headers["if-none-match"]
        ))
        guard !replies.isEmpty else { throw RecoveryJournalError.storageUnavailable }
        switch replies.removeFirst() {
        case .response(let response): return response
        case .missingErrorContext: throw S3ErrorType.noSuchKey
        }
    }
}


struct S3RecoveryJournalStoreTests {
    private let binding = RecoveryJournalBinding(environmentID: UUID(), datasetGeneration: UUID(), writerEpoch: 1)
    private let owner = "012345678901"
    private let region = "us-west-2"
    private let bucket = "journal-fixture"
    private let artifactBucket = "artifact-fixture"

    private var role: String { "arn:aws:iam::\(owner):role/fixture-writer" }
    private var key: String { binding.prefix + "reservations/1" }

    private func configuration() throws -> S3RecoveryJournalConfiguration {
        try .init(bucket: bucket, artifactBucket: artifactBucket, region: region, expectedOwner: owner, expectedRoleARN: role, binding: binding)
    }

    private func reservation() throws -> RecoveryJournalReservation {
        let team = UUID()
        return try .init(
            binding: binding,
            sequence: 1,
            operationID: UUID(),
            scopes: .init(read: [], write: [.team(team)]),
            operation: .init(action: .remove, teamID: team, membershipID: UUID(), principalID: UUID(), predecessorRole: .admin, predecessorVersion: 1)
        )
    }

    private func withStore(
        _ transport: JournalHTTPFixture,
        limits: RecoveryJournalLimits = .standard,
        perform: (S3RecoveryJournalStore) async throws -> Void
    ) async throws {
        let store = try S3RecoveryJournalStore(configuration: configuration(), transport: transport, credentials: .empty, limits: limits)
        do {
            try await perform(store)
        } catch {
            try? await store.shutdown()
            throw error
        }
        try await store.shutdown()
    }

    private func error(_ status: HTTPResponseStatus, code: String, headers: HTTPHeaders = [:]) -> JournalHTTPFixture.Reply {
        let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <Error>
              <Code>\(code)</Code>
              <Message>The resource you requested does not exist</Message>
              <Resource>/\(bucket)/\(key)</Resource>
              <RequestId>79104EXAMPLEB723</RequestId>
            </Error>
            """
        return .response(.init(status: status, headers: headers, body: .init(bytes: xml.utf8)))
    }

    private func object(_ bytes: Data, status: HTTPResponseStatus = .ok) -> JournalHTTPFixture.Reply {
        .response(.init(
            status: status,
            headers: ["content-length": String(bytes.count), "x-amz-checksum-sha256": RecoveryJournalEncoding.digest(bytes).base64EncodedString()],
            body: .init(bytes: bytes)
        ))
    }

    private func page(
        keys: [String],
        maxKeys: Int = 1_000,
        token: String? = nil,
        next: String? = nil,
        status: HTTPResponseStatus = .ok
    ) -> JournalHTTPFixture.Reply {
        let contents = keys.map { "<Contents><Key>\($0)</Key></Contents>" }.joined()
        let continuation = token.map { "<ContinuationToken>\($0)</ContinuationToken>" } ?? ""
        let nextContinuation = next.map { "<NextContinuationToken>\($0)</NextContinuationToken>" } ?? ""
        let xml = """
            <ListBucketResult><Name>\(bucket)</Name><Prefix>\(binding.prefix)</Prefix><MaxKeys>\(maxKeys)</MaxKeys>
            <KeyCount>\(keys.count)</KeyCount><IsTruncated>\(next != nil)</IsTruncated>
            \(continuation)\(nextContinuation)\(contents)</ListBucketResult>
            """
        return .response(.init(status: status, headers: [:], body: .init(bytes: xml.utf8)))
    }

    @Test
    func ordinaryBucketOwnerRoleAndRegionArePinned() throws {
        let config = try configuration()
        let environment = ["AWS_ROLE_ARN": role, "AWS_REGION": region, "AWS_WEB_IDENTITY_TOKEN_FILE": "/fixture/token"]
        try config.validateWorkload(environment: environment)
        for field in ["AWS_ROLE_ARN", "AWS_REGION", "AWS_DEFAULT_REGION", "AWS_ENDPOINT_URL_S3", "AWS_ENDPOINT_URL_STS"] {
            var wrong = environment
            wrong[field] = "invalid"
            #expect(throws: RecoveryJournalError.wrongBinding) { try config.validateWorkload(environment: wrong) }
        }
        for invalid in [artifactBucket, "arn:aws:s3:::fixture", "bad.example", "bad--x-s3", "bad-s3alias", "bad--ol-s3", "BadBucket"] {
            #expect(throws: RecoveryJournalError.wrongBinding) {
                try S3RecoveryJournalConfiguration(
                    bucket: invalid, artifactBucket: artifactBucket, region: region, expectedOwner: owner, expectedRoleARN: role, binding: binding
                )
            }
        }
        #expect(throws: RecoveryJournalError.wrongBinding) {
            try S3RecoveryJournalConfiguration(
                bucket: bucket, artifactBucket: artifactBucket, region: region, expectedOwner: "012345678902", expectedRoleARN: role, binding: binding
            )
        }
        #expect(throws: RecoveryJournalError.wrongBinding) {
            try S3RecoveryJournalConfiguration(
                bucket: bucket, artifactBucket: artifactBucket, region: "fake-region-1", expectedOwner: owner, expectedRoleARN: role, binding: binding
            )
        }
    }

    @Test
    func directAdapterUsesRegionalBucketAndExpectedOwnerForEveryRequest() async throws {
        let bytes = try RecoveryJournalEncoding.encode(reservation())
        let transport = JournalHTTPFixture([.response(.init(status: .ok, headers: [:])), object(bytes), page(keys: [key])])
        try await withStore(transport) { store in
            try await store.createIfAbsent(key: key, bytes: bytes)
            #expect(try await store.read(key: key) == bytes)
            #expect(try await store.keys(prefix: binding.prefix) == [key])
        }
        let calls = await transport.calls
        #expect(calls.map(\.method) == [.PUT, .GET, .GET])
        #expect(calls.allSatisfy { $0.host == "\(bucket).s3.\(region).amazonaws.com" && $0.owner == [owner] })
        #expect(calls.first?.precondition == ["*"])
    }

    @Test
    func transportRefusesUnexpectedDestinationsAndBoundsSTSResponses() async throws {
        let config = try configuration()
        let oversized = Data(repeating: 0, count: RecoveryJournalAWSHTTPClient.maximumControlResponseBytes + 1)
        let transport = JournalHTTPFixture([.response(.init(status: .ok, headers: [:], body: .init(bytes: oversized)))])
        let client = RecoveryJournalAWSHTTPClient(transport: transport, configuration: config)
        let invalid = [
            ("http://\(config.s3Host)/\(key)?x-id=GetObject", owner),
            ("https://other.s3.\(region).amazonaws.com/\(key)?x-id=GetObject", owner),
            ("https://\(config.s3Host)/\(key)?x-id=GetObject", "012345678902"),
            ("https://\(config.s3Host)/\(key)/?x-id=GetObject", owner),
            ("https://\(config.s3Host)/\(binding.prefix)reservations%252F1?x-id=GetObject", owner),
            ("https://\(config.s3Host)/\(key)?x-id=DeleteObject", owner)
        ]
        for (destination, expectedOwner) in invalid {
            let request = AWSHTTPRequest(
                url: try #require(URL(string: destination)), method: .GET, headers: ["x-amz-expected-bucket-owner": expectedOwner], body: .init()
            )
            await #expect(throws: RecoveryJournalError.wrongBinding) {
                try await client.execute(request: request, timeout: .seconds(1), logger: AWSClient.loggingDisabled)
            }
        }
        #expect(await transport.calls.isEmpty)
        let sts = AWSHTTPRequest(url: try #require(URL(string: "https://\(config.stsHost)/")), method: .POST, headers: [:], body: .init())
        await #expect(throws: RecoveryJournalError.storageUnavailable) {
            try await client.execute(request: sts, timeout: .seconds(1), logger: AWSClient.loggingDisabled)
        }
        #expect(await transport.calls.count == 1)
    }

    @Test
    func onlyConfirmedNoSuchKeyWithoutDeletionEvidenceIsAbsence() async throws {
        let transport = JournalHTTPFixture([
            error(.notFound, code: "NoSuchKey", headers: ["x-amz-request-id": "79104EXAMPLEB723"]),
            error(.forbidden, code: "NoSuchKey"),
            error(.notFound, code: "AccessDenied"),
            error(.notFound, code: "NoSuchKey", headers: ["x-amz-delete-marker": "true"]),
            error(.notFound, code: "NoSuchKey", headers: ["x-amz-version-id": "fixture"]),
            error(.notFound, code: "NoSuchKey", headers: ["x-amz-error-code": "AccessDenied"]),
            error(.notFound, code: "NoSuchKey", headers: ["x-amz-request-id": "OTHER"]),
            .missingErrorContext
        ])
        try await withStore(transport) { store in
            let missing = try await store.read(key: key)
            #expect(missing == nil)
            for _ in 0..<7 {
                await #expect(throws: RecoveryJournalError.storageUnavailable) { try await store.read(key: key) }
            }
        }
        #expect(await transport.calls.count == 8)
    }

    @Test
    func malformedOrOversizedRecordsCannotReachConditionalPut() async throws {
        let transport = JournalHTTPFixture([])
        try await withStore(transport) { store in
            for invalid in [Data("{".utf8), Data(repeating: 0, count: RecoveryJournalEncoding.maximumBytes + 1)] {
                await #expect(throws: RecoveryJournalError.invalidRecord) { try await store.createIfAbsent(key: key, bytes: invalid) }
            }
            let bytes = try RecoveryJournalEncoding.encode(reservation())
            await #expect(throws: RecoveryJournalError.wrongBinding) {
                try await store.createIfAbsent(key: binding.prefix + "reservations/2", bytes: bytes)
            }
        }
        #expect(await transport.calls.isEmpty)
    }

    @Test
    func oversizedAndMalformedHTTPBodiesFailBeforeDecoding() async throws {
        let controlLimit = RecoveryJournalAWSHTTPClient.maximumControlResponseBytes
        let stream = AsyncStream<ByteBuffer> { continuation in
            continuation.yield(ByteBuffer(bytes: [UInt8](repeating: 0, count: controlLimit)))
            continuation.yield(ByteBuffer(bytes: [0]))
            continuation.finish()
        }
        let oversizedRecord = Data(repeating: 0, count: RecoveryJournalEncoding.maximumBytes + 1)
        let oversizedPage = Data(repeating: 0, count: RecoveryJournalAWSHTTPClient.maximumPageBytes + 1)
        let transport = JournalHTTPFixture([
            object(Data("{".utf8)),
            .response(.init(status: .ok, headers: [:], body: .init(bytes: oversizedRecord))),
            .response(.init(status: .notFound, headers: [:], body: .init(asyncSequence: stream, length: nil))),
            .response(.init(status: .ok, headers: [:], body: .init(bytes: oversizedPage))),
            .response(.init(status: .ok, headers: [:], body: .init(string: "<ListBucketResult>")))
        ])
        try await withStore(transport) { store in
            await #expect(throws: RecoveryJournalError.invalidRecord) { try await store.read(key: key) }
            await #expect(throws: RecoveryJournalError.storageUnavailable) { try await store.read(key: key) }
            await #expect(throws: RecoveryJournalError.storageUnavailable) { try await store.read(key: key) }
            await #expect(throws: RecoveryJournalError.storageUnavailable) { try await store.keys(prefix: binding.prefix) }
            await #expect(throws: RecoveryJournalError.self) { try await store.keys(prefix: binding.prefix) }
        }
        #expect(await transport.calls.count == 5)
    }
}


extension S3RecoveryJournalStoreTests {
    @Test
    func missingKeyUsesTheDecodedObjectPathWithoutTheQuery() async throws {
        let config = try configuration()
        let transport = JournalHTTPFixture([error(.notFound, code: "NoSuchKey")])
        let client = RecoveryJournalAWSHTTPClient(transport: transport, configuration: config)
        let url = try #require(URL(string: "https://\(config.s3Host)/\(binding.prefix)reservations%2F%31?x-id=GetObject"))
        let request = AWSHTTPRequest(url: url, method: .GET, headers: ["x-amz-expected-bucket-owner": owner], body: .init())
        let response = try await client.execute(request: request, timeout: .seconds(1), logger: AWSClient.loggingDisabled)
        #expect(response.status == .notFound)
    }

    @Test
    func missingKeyRequiresCompleteAndConsistentObjectIdentity() async throws {
        let message = "<Message>The specified key does not exist.</Message>"
        let requestID = "<RequestId>79104EXAMPLEB723</RequestId>"
        let keyField = "<Key>\(key)</Key>"
        let resource = "<Resource>/\(bucket)/\(key)</Resource>"
        let bucketField = "<BucketName>\(bucket)</BucketName>"
        let invalid = [
            "", bucketField, "<Key/>", "<Resource/>", "<Key>fixture</Key>", "<Resource>/\(key)</Resource>",
            "<Resource>/other/\(key)</Resource>", "<Resource>/\(bucket)/\(key)?x-id=GetObject</Resource>",
            "<Resource>/\(bucket)/\(binding.prefix)reservations%2F1</Resource>",
            "\(resource)<Key>\(binding.prefix)results/1</Key>", "\(resource)<BucketName>other</BucketName>",
            "\(keyField)<Resource>/\(bucket)/\(binding.prefix)reservations/2</Resource>",
            "\(keyField)<BucketName/>", "\(keyField)\(keyField)", "\(resource)\(resource)",
            "\(keyField)<HostId/>", "\(keyField)<DeleteMarker>true</DeleteMarker>"
        ].map { message + $0 + requestID } + [
            keyField + requestID, "<Message/>" + keyField + requestID,
            message + keyField, message + keyField + "<RequestId> </RequestId>", message + keyField + requestID + requestID
        ]
        let valid = message + keyField + bucketField + resource + requestID
        func envelope(_ fields: String) -> String {
            "<Error><Code>NoSuchKey</Code>\(fields)</Error>"
        }
        try await checkMissingKeyEnvelopes(invalid: invalid.map(envelope), valid: envelope(valid))
    }

    @Test
    func ambiguousRawNotFoundEnvelopesAreRejectedBeforeSDKDecoding() async throws {
        let details = "<Message>The specified key does not exist.</Message><Key>\(key)</Key><RequestId>79104EXAMPLEB723</RequestId>"
        let ambiguous = [
            "<Error><Code>NoSuchKey</Code><Code>AccessDenied</Code>\(details)</Error>",
            "<Error><Code>AccessDenied</Code><Code>NoSuchKey</Code>\(details)</Error>",
            "<Error><Code>NoSuchKey</Code><Code>NoSuchKey</Code>\(details)</Error>",
            "<Error><Code>NoSuchKey</Code><code>AccessDenied</code>\(details)</Error>",
            "<Error><Code>NoSuchKey</Code><ErrorCode>AccessDenied</ErrorCode>\(details)</Error>",
            "<Error><Code>NoSuchKey</Code><x-amz-error-code>AccessDenied</x-amz-error-code>\(details)</Error>",
            "<Error><Code>NoSuchKey</Code><x-amzn-errortype>AccessDenied</x-amzn-errortype>\(details)</Error>",
            "<Error><Code>NoSuchKey</Code><Co-de>AccessDenied</Co-de>\(details)</Error>",
            "<Error><Code>NoSuchKey</Code><Details><Code>AccessDenied</Code></Details>\(details)</Error>",
            "<Error><Code>prefix#NoSuchKey</Code>\(details)</Error>",
            "<Error><Code>NoSuch<Key/>Key</Code>\(details)</Error>",
            "<Error><Code>NoSuch<!--ambiguous-->Key</Code>\(details)</Error>",
            "<Error><Code><![CDATA[NoSuchKey]]></Code>\(details)</Error>",
            "<Error><Code> NoSuchKey </Code>\(details)</Error>",
            "<Error><Code>NoSuchKey</Code><Code/>\(details)</Error>",
            "<Error>\(details)</Error>",
            "<Unexpected><Code>NoSuchKey</Code>\(details)</Unexpected>",
            "<!DOCTYPE Error [<!ENTITY missing 'NoSuchKey'>]><Error><Code>&missing;</Code>\(details)</Error>"
        ]
        let valid = """
            <Error xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Code>NoSuchKey</Code>\(details)<HostId>fixture</HostId></Error>
            """
        try await checkMissingKeyEnvelopes(invalid: ambiguous, valid: valid)
    }

    private func checkMissingKeyEnvelopes(invalid: [String], valid: String) async throws {
        let replies = (invalid + [valid, valid]).map { xml in
            JournalHTTPFixture.Reply.response(.init(status: .notFound, headers: [:], body: .init(string: xml)))
        }
        let transport = JournalHTTPFixture(replies)
        try await withStore(transport) { store in
            for _ in invalid {
                await #expect(throws: RecoveryJournalError.storageUnavailable) { try await store.read(key: key) }
            }
            await #expect(throws: RecoveryJournalError.storageUnavailable) { try await store.read(key: binding.prefix + "reservations/2") }
            let absent = try await store.read(key: key)
            #expect(absent == nil)
        }
        #expect(await transport.calls.count == replies.count)
    }

    @Test
    func unexpectedSuccessStatusesCannotConfirmObjectsListingsOrWrites() async throws {
        let bytes = try RecoveryJournalEncoding.encode(reservation())
        let transport = JournalHTTPFixture([
            object(bytes, status: .partialContent),
            object(bytes, status: .created),
            page(keys: [key], status: .partialContent),
            page(keys: [key], status: .accepted),
            .response(.init(status: .noContent, headers: [:])),
            object(bytes),
            page(keys: [key])
        ])
        try await withStore(transport) { store in
            for _ in 0..<2 {
                await #expect(throws: RecoveryJournalError.storageUnavailable) { try await store.read(key: key) }
            }
            for _ in 0..<2 {
                await #expect(throws: RecoveryJournalError.storageUnavailable) { try await store.keys(prefix: binding.prefix) }
            }
            await #expect(throws: RecoveryJournalError.writeUnconfirmed) { try await store.createIfAbsent(key: key, bytes: bytes) }
            let record = try await store.read(key: key)
            let keys = try await store.keys(prefix: binding.prefix)
            #expect(record == bytes)
            #expect(keys == [key])
        }
        #expect(await transport.calls.count == 7)
    }

    @Test
    func paginationIsCompleteOrFailsAtItsLimits() async throws {
        let secondKey = binding.prefix + "reservations/2"
        let limits = RecoveryJournalLimits(maximumObjects: 2, maximumPages: 2, maximumHistoryBytes: 1_024)
        let complete = JournalHTTPFixture([page(keys: [key], maxKeys: 2, next: "next"), page(keys: [secondKey], maxKeys: 2, token: "next")])
        try await withStore(complete, limits: limits) { store in
            let keys = try await store.keys(prefix: binding.prefix)
            #expect(keys == [key, secondKey])
        }
        let limited = JournalHTTPFixture([page(keys: [key], maxKeys: 2, next: "next"), page(keys: [secondKey], maxKeys: 2, token: "next")])
        try await withStore(limited, limits: .init(maximumObjects: 2, maximumPages: 1, maximumHistoryBytes: 1_024)) { store in
            await #expect(throws: RecoveryJournalError.historyLimitExceeded) { try await store.keys(prefix: binding.prefix) }
        }
        #expect(await limited.calls.count == 1)
        let duplicate = JournalHTTPFixture([page(keys: [key], maxKeys: 2, next: "next"), page(keys: [key], maxKeys: 2, token: "next")])
        try await withStore(duplicate, limits: limits) { store in
            await #expect(throws: RecoveryJournalError.incompleteHistory) { try await store.keys(prefix: binding.prefix) }
        }
        let repeatedToken = JournalHTTPFixture([
            page(keys: [key], maxKeys: 2, next: "next"), page(keys: [secondKey], maxKeys: 2, token: "next", next: "next")
        ])
        try await withStore(repeatedToken, limits: limits) { store in
            await #expect(throws: RecoveryJournalError.incompleteHistory) { try await store.keys(prefix: binding.prefix) }
        }
        let excess = JournalHTTPFixture([
            page(keys: [key, secondKey], maxKeys: 2, next: "next"), page(keys: [binding.prefix + "results/1"], maxKeys: 2, token: "next")
        ])
        try await withStore(excess, limits: limits) { store in
            await #expect(throws: RecoveryJournalError.historyLimitExceeded) { try await store.keys(prefix: binding.prefix) }
        }
    }
}


extension S3RecoveryJournalStoreTests {
    @Test
    func directAdapterRejectsDuplicateCascadeAndAuditIDs() async throws {
        let original = try reservation()
        let invitation = RecoveryMembershipEffect.InvitationRevocation(invitationID: UUID(), effectiveAtMicroseconds: 100, auditID: UUID())
        let grant = RecoveryMembershipEffect.GrantRevocation(
            studyID: UUID(), grantID: UUID(), kind: .dataReader, effectiveAtMicroseconds: 100, auditID: UUID()
        )
        let operation = RecoveryMembershipOperation(
            action: try original.operation.membership.action,
            teamID: try original.operation.membership.teamID,
            membershipID: try original.operation.membership.membershipID,
            principalID: try original.operation.membership.principalID,
            predecessorRole: try original.operation.membership.predecessorRole,
            predecessorVersion: try original.operation.membership.predecessorVersion,
            invitationIDs: [invitation.invitationID],
            grantIDs: [grant.grantID]
        )
        let reservation = try RecoveryJournalReservation(
            binding: original.binding,
            sequence: original.sequence,
            operationID: original.operationID,
            scopes: .init(read: [], write: [.team(operation.teamID), .study(team: operation.teamID, study: grant.studyID)]),
            operation: operation
        )
        let memberAudit = UUID()
        let effect = RecoveryMembershipEffect(
            state: .removed, resultingVersion: 2, effectiveAtMicroseconds: 101, auditID: memberAudit, invitations: [invitation], grants: [grant]
        )
        let result = try RecoveryJournalResult(reservation: reservation, outcome: .restricted(effect))
        let json = String(decoding: try RecoveryJournalEncoding.encode(result), as: UTF8.self)
        let invitationJSON = String(decoding: try RecoveryJournalEncoding.encode(invitation), as: UTF8.self)
        let grantJSON = String(decoding: try RecoveryJournalEncoding.encode(grant), as: UTF8.self)
        let malformed = [
            json.replacingOccurrences(of: "[\(invitationJSON)]", with: "[\(invitationJSON),\(invitationJSON)]"),
            json.replacingOccurrences(of: "[\(grantJSON)]", with: "[\(grantJSON),\(grantJSON)]"),
            json.replacingOccurrences(of: memberAudit.uuidString, with: invitation.auditID.uuidString)
        ]
        #expect(malformed.allSatisfy { $0 != json })
        let records = malformed.map { Data($0.utf8) }
        let transport = JournalHTTPFixture(records.map { object($0) })
        let resultKey = binding.prefix + "results/1"
        try await withStore(transport) { store in
            for bytes in records {
                await #expect(throws: RecoveryJournalError.invalidRecord) { try await store.createIfAbsent(key: resultKey, bytes: bytes) }
                await #expect(throws: RecoveryJournalError.invalidRecord) { try await store.read(key: resultKey) }
            }
        }
        #expect(await transport.calls.map(\.method) == [.GET, .GET, .GET])
    }
}
