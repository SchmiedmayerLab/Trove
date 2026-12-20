//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


struct ClinicalRecordBundleTests {
    @Test
    func explicitNullCompressionAndAmbiguousEnvelopeMembersAreRejectedBeforeIdentityAdmission() async throws {
        try await TestApp.withApp(token: .participant(subject: "test-participant"), validator: ClinicalEventBatchTests.validator()) { app, token in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let original = try LocalPointEventFixture.bytes(source: fixture.source)
            let event = try ClinicalEventBatchTests.submission(original, fixture: fixture)
            let identity = try Self.bundle([event], sourceID: fixture.source.id)
            let bytes = try JSONEncoder().encode(identity)
            try #require(bytes.first == UInt8(ascii: "{"))
            let route = "\(apiBasePath)/participant/sources/\(fixture.source.id)/record-bundles"
            try await Self.rejectMalformedEnvelopes(identity, bytes: bytes, fixture: fixture, on: app, token: token)
            try await app.test(.POST, route, beforeRequest: {
                $0.bearerAuth(token)
                $0.sourceInstallation(fixture.installationID)
                $0.headers.contentType = .json
                $0.body = .init(data: bytes)
            }) { response in
                #expect(response.status == .ok)
                let results = try response.content.decode([Components.Schemas.EventBatchResult].self)
                try #require(results.count == 1)
                guard case .EventReceipt(let receipt) = results[0] else {
                    Issue.record("Identity record was not admitted")
                    return
                }
                #expect(receipt.payloadSHA256 == identity.records[0].commitment.payloadSHA256)
                try await ClinicalEventStoreTests.expectRows(events: 1, nodes: receipt.nodeCount, facts: 1, grants: 2, on: app.db)
            }
        }
    }

    @Test(arguments: ["base64", "graph", "size"])
    func invalidTransportCannotAdmitAnyRecord(change: String) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let event = try ClinicalEventBatchTests.submission(LocalPointEventFixture.bytes(source: fixture.source), fixture: fixture)
            var request = try Self.bundle([event], sourceID: fixture.source.id)
            let expected: Int
            switch change {
            case "base64":
                request.bundleBase64 = "e30"
                expected = 400
            case "graph":
                request.bundleBase64 = Data("{}".utf8).base64EncodedString()
                expected = 422
            default:
                request.bundleBase64 = Data(repeating: 32, count: EventSubmissionLimits.maximumBundleBytes + 1).base64EncodedString()
                expected = 413
            }
            await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                await #expect {
                    try await TestApp.clinicalService(database: app.db, validator: ClinicalEventBatchTests.validator())
                        .acceptBundle(request, sourceID: fixture.source.id, installation: fixture.installation)
                } throws: { ($0 as? ServerError)?.status.code == expected }
            }
            try await ClinicalEventStoreTests.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
        }
    }

    @Test(arguments: ["incorrect-count", "oversize", "truncated", "trailing", "concatenated", "window", "decoded-graph"])
    func invalidCompressedTransportCannotAdmitAnyRecord(change: String) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let event = try ClinicalEventBatchTests.submission(LocalPointEventFixture.bytes(source: fixture.source), fixture: fixture)
            let original = try Self.compressed(Self.bundle([event], sourceID: fixture.source.id))
            let (candidate, status) = try Self.invalidCompressedRequest(original, change: change)
            let validator = ClinicalEventBatchTests.validator {
                Issue.record("Unverified decoded bytes reached the validator")
            }
            await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                await #expect {
                    try await TestApp.clinicalService(database: app.db, validator: validator)
                        .acceptBundle(candidate, sourceID: fixture.source.id, installation: fixture.installation)
                } throws: { ($0 as? ServerError)?.status.code == status }
            }
            try await ClinicalEventStoreTests.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
        }
    }

    @Test
    func unauthorizedInstallationIsRejectedBeforeCompressedFrameInspection() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let event = try ClinicalEventBatchTests.submission(LocalPointEventFixture.bytes(source: fixture.source), fixture: fixture)
            var request = try Self.bundle([event], sourceID: fixture.source.id)
            request.bundleBase64 = "eA=="
            request.bundleCompression = .init(encoding: .zstd, decodedByteCount: 1)
            let candidate = request
            let other = UUID()
            let invalid = try SourceInstallationProof(
                registrationID: other.uuidString.lowercased(), credentialBase64: SourceBindingFixture.credentialBase64(other)
            )
            await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = TestApp.clinicalService(database: app.db, validator: ClinicalEventBatchTests.validator {
                    Issue.record("Unauthorized or malformed data reached the validator")
                })
                await #expect {
                    try await service.acceptBundle(candidate, sourceID: fixture.source.id, installation: invalid)
                } throws: { ($0 as? ServerError)?.status.code == 403 }
                await #expect {
                    try await service.acceptBundle(candidate, sourceID: fixture.source.id, installation: fixture.installation)
                } throws: { ($0 as? ServerError)?.status.code == 400 }
            }
            try await ClinicalEventStoreTests.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
        }
    }

    @Test
    func rejectedSiblingDoesNotPreventCustodyAndRegroupedReplay() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let events = try (1...3).map {
                try ClinicalEventBatchTests.submission(
                    LocalPointEventFixture.bytes(source: fixture.source, sequence: UInt64($0), recordID: "sample-\($0)"), fixture: fixture
                )
            }
            var submitted = events
            submitted[1].targets[0].consentId = UUID().uuidString
            let request = try Self.compressed(Self.bundle(submitted, sourceID: fixture.source.id))
            #expect(request.bundleCompression?.encoding == .zstd)
            let outcomes = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await TestApp.clinicalService(database: app.db, validator: ClinicalEventBatchTests.validator())
                    .acceptBundle(request, sourceID: fixture.source.id, installation: fixture.installation)
            }
            try #require(outcomes.count == 3)
            guard case .EventReceipt(let first) = outcomes[0], case .EventReceipt = outcomes[2] else {
                Issue.record("Valid sibling records were not admitted")
                return
            }
            #expect(outcomes[1].problemStatus == 404)
            try await ClinicalEventStoreTests.expectRows(events: 2, nodes: 2 * first.nodeCount, facts: 2, grants: 4, on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            let retained = try await sql.raw("SELECT raw_bytes FROM clinical_events").all()
            #expect(try Set(retained.map { try $0.decode(column: "raw_bytes", as: Data.self) }) == Set([events[0], events[2]].compactMap {
                Data(base64Encoded: $0.eventBase64)
            }))
            try await TestDatabase.withRestartedApplication(app) { reopened in
                try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    let regrouped = try Self.bundle([events[2], events[0]], sourceID: fixture.source.id, packedAt: Date().addingTimeInterval(100))
                    let replay = try await TestApp.clinicalService(database: reopened.db, validator: ClinicalEventBatchTests.validator())
                        .acceptBundle(regrouped, sourceID: fixture.source.id, installation: fixture.installation)
                    #expect(replay == [outcomes[2], outcomes[0]])
                }
            }
        }
    }

    @Test(arguments: ["duplicate", "missing", "unknown"])
    func invalidInventoryCannotAdmitAPrefix(change: String) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let events = try (1...2).map {
                try ClinicalEventBatchTests.submission(
                    LocalPointEventFixture.bytes(source: fixture.source, sequence: UInt64($0), recordID: "sample-\($0)"), fixture: fixture
                )
            }
            var request = try Self.bundle(events, sourceID: fixture.source.id)
            switch change {
            case "duplicate": request.records[1] = request.records[0]
            case "missing": request.records.removeLast()
            default: request.records[1].commitment.producerEventIdentifier.value = "unknown"
            }
            await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                await #expect {
                    try await TestApp.clinicalService(database: app.db, validator: ClinicalEventBatchTests.validator())
                        .acceptBundle(request, sourceID: fixture.source.id, installation: fixture.installation)
                } throws: { ($0 as? ServerError)?.status.code == 400 }
            }
            try await ClinicalEventStoreTests.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
        }
    }

    @Test(arguments: [false, true])
    func invalidRecordCommitmentDoesNotAdmitItsBytesOrRejectASibling(changeDigest: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let events = try (1...2).map {
                try ClinicalEventBatchTests.submission(
                    LocalPointEventFixture.bytes(source: fixture.source, sequence: UInt64($0), recordID: "sample-\($0)"), fixture: fixture
                )
            }
            var request = try Self.compressed(Self.bundle(events, sourceID: fixture.source.id))
            if changeDigest {
                request.records[0].commitment.payloadSHA256 = String(repeating: "0", count: 64)
            } else {
                request.records[0].entryFullUrls.removeFirst()
            }
            let results = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await TestApp.clinicalService(database: app.db, validator: ClinicalEventBatchTests.validator())
                    .acceptBundle(request, sourceID: fixture.source.id, installation: fixture.installation)
            }
            #expect(results[0].problemStatus == 400)
            guard case .EventReceipt(let receipt) = results[1] else {
                Issue.record("Valid sibling was not admitted")
                return
            }
            try await ClinicalEventStoreTests.expectRows(events: 1, nodes: receipt.nodeCount, facts: 1, grants: 2, on: app.db)
        }
    }
}


extension ClinicalRecordBundleTests {
    private static func rejectMalformedEnvelopes(
        _ identity: Components.Schemas.RecordBundleSubmission,
        bytes: Data,
        fixture: ClinicalEventStoreTests.Fixture,
        on app: Application,
        token: String?
    ) async throws {
        let route = "\(apiBasePath)/participant/sources/\(fixture.source.id)/record-bundles"
        let encodedBundle = String(decoding: try JSONEncoder().encode(identity.bundleBase64), as: UTF8.self)
        let malformedPrefixes = [
            #"{"bundleCompression":null,"#,
            #"{"bundle\u0043ompression":null,"#,
            #"{"bundleCompression":{},"bundle\u0043ompression":null,"#,
            "{\"bundleBase64\":\(encodedBundle),",
            #"{"unexpected":true,"#
        ]
        for prefix in malformedPrefixes {
            let malformed = Data(prefix.utf8) + Data(bytes.dropFirst())
            try await app.test(.POST, route, beforeRequest: {
                $0.bearerAuth(token)
                $0.sourceInstallation(fixture.installationID)
                $0.headers.contentType = .json
                $0.body = .init(data: malformed)
            }) { response in
                #expect(response.status == .badRequest)
                #expect(!response.body.string.contains(identity.bundleBase64))
            }
            try await ClinicalEventStoreTests.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
        }
    }

    private static func invalidCompressedRequest(
        _ original: Components.Schemas.RecordBundleSubmission,
        change: String
    ) throws -> (Components.Schemas.RecordBundleSubmission, Int) {
        var request = original
        var descriptor = try #require(request.bundleCompression)
        let frame = try #require(Data(base64Encoded: request.bundleBase64))
        var expected = 400
        switch change {
        case "incorrect-count": descriptor.decodedByteCount += 1
        case "oversize":
            descriptor.decodedByteCount = EventSubmissionLimits.maximumBundleBytes + 1
            expected = 413
        case "truncated": request.bundleBase64 = Data(frame.dropLast()).base64EncodedString()
        case "trailing": request.bundleBase64 = (frame + Data([0])).base64EncodedString()
        case "concatenated": request.bundleBase64 = (frame + frame).base64EncodedString()
        case "decoded-graph":
            request = try RecordBundleTransport.submission(
                bundle: Data(repeating: 32, count: 8_192), records: request.records, limits: .standard
            )
            descriptor = try #require(request.bundleCompression)
            expected = 422
        default:
            request.bundleBase64 = Data([0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x70, 0x09, 0x00, 0x00, 0x78]).base64EncodedString()
            descriptor.decodedByteCount = 1
        }
        request.bundleCompression = descriptor
        return (request, expected)
    }

    private static func compressed(
        _ identity: Components.Schemas.RecordBundleSubmission
    ) throws -> Components.Schemas.RecordBundleSubmission {
        let bytes = try #require(Data(base64Encoded: identity.bundleBase64))
        let request = try RecordBundleTransport.submission(bundle: bytes, records: identity.records, limits: .standard)
        try #require(request.bundleCompression != nil)
        #expect(try RecordBundleTransport.decodedBundle(request, limits: .standard) == bytes)
        return request
    }

    static func bundle(
        _ events: [Components.Schemas.EventSubmission], sourceID: UUID, packedAt: Date = Date()
    ) throws -> Components.Schemas.RecordBundleSubmission {
        let records = try events.map { try ExchangeRecord(validating: #require(Data(base64Encoded: $0.eventBase64))) }
        var packer = ExchangeBundlePacker(kind: try #require(records.first).kind)
        let members = try zip(records, events).map { record, event in
            try #require(packer.insert(record) == .inserted)
            let targets = try event.targets.map {
                EventTargetIntent.Target(consentID: try #require(UUID(uuidString: $0.consentId)), outputFullURLs: $0.outputFullUrls)
            }
            let commitment = try EventSubmissionCommitment(sourceID: sourceID, originalBytes: record.json, targets: targets)
            return try Components.Schemas.RecordBundleMember(
                commitment: commitment.receiptLookup, entryFullUrls: ExchangeRecordBytes(record).entryFullURLs
            )
        }
        return try .init(bundleBase64: packer.bundle(packedAt: packedAt).json.base64EncodedString(), records: members)
    }
}
