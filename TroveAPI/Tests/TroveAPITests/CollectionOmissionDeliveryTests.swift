//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import CTroveDeliverySQLite
import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing
@testable import TroveAPIClient


struct CollectionOmissionDeliveryTests {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test
    func omissionCommitsWithTheCursorAndAnIdenticalOmissionIsRetainedOnce() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let omission = try Self.omission()
            try await Self.stage([omission, omission], in: journal, cursor: Data([1]))
            try await Self.stage([omission], in: journal, cursor: Data([2]))
            #expect(try await journal.pendingOmissionIDs().count == 1)
            #expect(try await journal.checkpoint(for: DeliveryFixture.sourceID).cursor == Data([2]))
            let id = try #require(await journal.pendingOmissionIDs().first)
            #expect(try await journal.omission(id) == omission)
        }
    }

    @Test
    func reconciliationAfterReceiptReusesTheSubmissionIdentityForExpandedTargets() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let addedConsent = UUID()
            let expanded = try Self.omission(consents: [DeliveryFixture.consentID, addedConsent])
            let transport = OmissionTransport(behavior: .acceptOnly(1))
            let drainer = try Self.drainer(journal, transport: transport)

            try await Self.stage([Self.omission()], in: journal, cursor: Data([1]))
            _ = try await drainer.drain()
            #expect(try await journal.pendingOmissionIDs().isEmpty)
            await journal.close()
            let reopened = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            try await Self.stage([expanded], in: reopened, cursor: Data([2]))
            _ = try await Self.drainer(reopened, transport: transport).drain()
            #expect(try await reopened.pendingOmissionIDs().isEmpty)
            await reopened.close()

            let submissions = await transport.submissions.flatMap(\.omissions)
            #expect(submissions.count == 2)
            #expect(Set(submissions.map(\.omissionId)).count == 1)
            #expect(Set(submissions.last?.consentIds ?? []) == Set(expanded.consentIDs.map { $0.uuidString.lowercased() }))
        }
    }

    @Test(arguments: [false, true])
    func lateTerminalResultLeavesTheExpandedTargetsQueued(allClosed: Bool) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let original = try Self.omission()
            let expanded = try Self.omission(consents: [DeliveryFixture.consentID, UUID()])
            try await Self.stage([original], in: journal, cursor: Data([1]))
            let transport = OmissionTransport(behavior: allClosed ? .boundClosure : .acceptOnly(1)) { submission in
                // Acquisition stages the expanded set while the first request is awaiting a response.
                if submission.omissions.first?.consentIds.count == 1 {
                    try await Self.stage([expanded], in: journal, cursor: Data([2]))
                }
            }
            let drainer = try Self.drainer(journal, transport: transport)
            _ = try await drainer.drain()
            let pending = try await journal.pendingOmissionIDs()
            #expect(pending.count == 1)
            #expect(try await journal.omission(#require(pending.first)) == expanded)
            #expect(try await journal.checkpoint(for: DeliveryFixture.sourceID).cursor == Data([2]))

            await transport.configure(.acceptOnly(1))
            _ = try await drainer.drain()
            #expect(try await journal.pendingOmissionIDs().isEmpty)
            let submissions = await transport.submissions.flatMap(\.omissions)
            #expect(submissions.count == 2)
            #expect(Set(submissions.map(\.omissionId)).count == 1)
        }
    }

    @Test
    func readyTargetSetsWithTheSameIdentityAreSentInDifferentBatches() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let firstTargets = (0..<16).map { _ in UUID() }
            let laterTargets = (0..<16).map { _ in UUID() }
            try await Self.stage([Self.omission(consents: firstTargets), Self.omission(consents: laterTargets)], in: journal, cursor: Data([1]))
            let transport = OmissionTransport(behavior: .acceptOnly(1))
            _ = try await Self.drainer(journal, transport: transport).drain()
            let submissions = await transport.submissions
            #expect(submissions.map { $0.omissions.count } == [1, 1])
            #expect(Set(submissions.flatMap(\.omissions).map(\.omissionId)).count == 1)
            #expect(submissions.flatMap(\.omissions).map { Set($0.consentIds) } ==
                [firstTargets, laterTargets].map { Set($0.map { $0.uuidString.lowercased() }) })
            #expect(try await journal.pendingOmissionIDs().isEmpty)
        }
    }

    @Test(arguments: [OmissionTransport.Behavior.status(410), .genericClosure, .reorderedClosures, .wrongClosureTargets])
    func unboundOrMismatchedClosureNeverRemovesQueuedOmissions(behavior: OmissionTransport.Behavior) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            try await Self.stage([Self.omission(value: "a"), Self.omission(value: "b")], in: journal, cursor: Data([1]))
            let pending = try await journal.pendingOmissionIDs()
            let transport = OmissionTransport(behavior: behavior)
            _ = try await Self.drainer(journal, transport: transport).drain()
            #expect(try await journal.pendingOmissionIDs() == pending)
        }
    }

    @Test(arguments: [false, true])
    func unconfirmedClosureDoesNotDelayReceiptsForOtherMembers(malformed: Bool) async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            let omissions = try ["a", "b", "c"].map { try Self.omission(value: $0) }
            try await Self.stage(omissions, in: journal, cursor: Data([1]))
            let pending = try await journal.pendingOmissionIDs()
            let transport = OmissionTransport(behavior: .mixedClosure(malformed: malformed))
            _ = try await Self.drainer(journal, transport: transport).drain()
            #expect(try await journal.pendingOmissionIDs() == [pending[1]])
            #expect(try await journal.omissionStatus(for: pending[0]) == .reported)
            #expect(try await journal.omissionStatus(for: pending[2]) == .reported)
            #expect(try await journal.omission(pending[1]) == omissions[1])

            await transport.configure(.boundClosure)
            _ = try await Self.drainer(journal, transport: transport, at: Self.start.addingTimeInterval(600)).drain()
            #expect(try await journal.pendingOmissionIDs().isEmpty)
        }
    }

    @Test
    func omissionCapacityRefusesTheWholePageAndKeepsTheCursor() async throws {
        try await DeliveryFixture.withJournal(limits: .init(maximumOmissions: 1)) { journal, _ in
            try await Self.stage([Self.omission(value: "a")], in: journal, cursor: Data([1]))
            await #expect(throws: DeliveryJournalError.capacityExceeded) {
                try await Self.stage([Self.omission(value: "b")], in: journal, cursor: Data([2]))
            }
            #expect(try await journal.checkpoint(for: DeliveryFixture.sourceID).cursor == Data([1]))
            #expect(try await journal.pendingOmissionIDs().count == 1)
        }
    }

    @Test
    func uploadRemovesOnlyTheAcknowledgedEntryAndSendsNoClinicalPayload() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            try await Self.stage([Self.omission(value: "a"), Self.omission(value: "b")], in: journal, cursor: Data([1]))
            let transport = OmissionTransport(behavior: .acceptOnly(1))
            _ = try await Self.drainer(journal, transport: transport).drain()
            let submission = try #require(await transport.submissions.first)
            #expect(submission.omissions.count == 2)
            #expect(submission.omissions.allSatisfy { $0.consentIds == [DeliveryFixture.consentID.uuidString.lowercased()] })
            #expect(await transport.paths == ["/participant/sources/\(DeliveryFixture.sourceID.uuidString.lowercased())/omissions"])
            let headers = try #require(await transport.installationIDs.first)
            #expect(headers == DeliveryFixture.epoch.uuidString.lowercased())
            let remaining = try await journal.pendingOmissionIDs()
            #expect(remaining.count == 1)
            #expect(try await journal.omissionStatus(for: #require(remaining.first)) == .blocked(.rejected(statusCode: 403)))
            #expect(try await journal.hasBlockedOmissions())
        }
    }

    @Test
    func transientFailureDefersAndTheSameEntryIsRetriedWithItsIdentity() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            try await Self.stage([Self.omission()], in: journal, cursor: Data([1]))
            let transport = OmissionTransport(behavior: .status(503))
            _ = try await Self.drainer(journal, transport: transport).drain()
            let id = try #require(await journal.pendingOmissionIDs().first)
            guard case .waiting = try await journal.omissionStatus(for: id) else {
                Issue.record("A transient failure did not defer the omission")
                return
            }
            _ = try await Self.drainer(journal, transport: transport).drain()
            #expect(await transport.submissions.count == 1)
            await transport.configure(.acceptOnly(1))
            _ = try await Self.drainer(journal, transport: transport, at: Self.start.addingTimeInterval(600)).drain()
            let submissions = await transport.submissions
            #expect(submissions.count == 2 && submissions[0] == submissions[1])
            let expected = try Self.omission().submissionID(sourceID: DeliveryFixture.sourceID)
            #expect(submissions[1].omissions.first?.omissionId == expected.uuidString.lowercased())
            #expect(try await journal.pendingOmissionIDs().isEmpty)
            #expect(try await journal.omissionStatus(for: id) == .reported)
        }
    }

    @Test
    func mismatchedReceiptAndRevokedSourceKeepTheEntry() async throws {
        try await DeliveryFixture.withJournal { journal, _ in
            try await Self.stage([Self.omission()], in: journal, cursor: Data([1]))
            let id = try #require(await journal.pendingOmissionIDs().first)
            let transport = OmissionTransport(behavior: .scopedReceipt { original in
                var receipt = original
                receipt.omissionId = id.uuidString.lowercased()
                return receipt
            })
            _ = try await Self.drainer(journal, transport: transport).drain()
            #expect(try await journal.omissionStatus(for: id) == .blocked(.invalidReceipt))
        }
        try await DeliveryFixture.withJournal { journal, _ in
            try await Self.stage([Self.omission()], in: journal, cursor: Data([1]))
            let setup = try await journal.sourceSetup(for: DeliveryFixture.epoch)
            var binding = try #require(setup.binding)
            binding.source.revokedAt = binding.source.createdAt
            try await journal.confirmSource(binding, for: setup)
            let transport = OmissionTransport(behavior: .acceptOnly(1))
            _ = try await Self.drainer(journal, transport: transport).drain()
            #expect(await transport.submissions.isEmpty)
            let id = try #require(await journal.pendingOmissionIDs().first)
            #expect(try await journal.omissionStatus(for: id) == .blocked(.rejected(statusCode: 409)))
        }
    }

    @Test
    func formatTwentyFiveUpgradesWithoutTouchingQueuedWork() async throws {
        try await DeliveryFixture.withJournal { journal, url in
            let ids = try await DeliveryFixture.stage(journal, changes: ["queued-before-omissions"])
            let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
            await journal.close()
            try Self.downgrade(url, to: 25)
            let reopened = try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            #expect(try await reopened.pendingDeliveryIDs() == ids)
            #expect(try await reopened.checkpoint(for: DeliveryFixture.sourceID) == checkpoint)
            try await Self.stage([Self.omission()], in: reopened, cursor: Data([9]))
            #expect(try await reopened.pendingOmissionIDs().count == 1)
            await reopened.close()
            #expect(try Self.schemaVersion(url) == DeliveryJournalSchema.version)
        }
    }

    @Test(arguments: [Int64(21), 22, 29])
    func anotherBuildsFormatFailsWithoutChangingTheJournal(version: Int64) async throws {
        try await DeliveryFixture.withJournal { journal, url in
            _ = try await DeliveryFixture.stage(journal, changes: ["retained"])
            await journal.close()
            let database = try DeliverySQLite(url: url)
            try database.execute("PRAGMA user_version = \(version)")
            database.close()
            let original = try Data(contentsOf: url)
            #expect(throws: DeliveryJournalError.unsupportedFormat) {
                try EventDeliveryJournal(url: url, scope: DeliveryFixture.scope, mode: .openExisting)
            }
            #expect(try Data(contentsOf: url) == original)
        }
    }

    @Test
    func submissionIdentityBindsTheSourceRouteRecordAndEvidence() throws {
        let source = DeliveryFixture.sourceID
        let original = try Self.omission()
        let identity = try original.submissionID(sourceID: source)
        #expect(try Self.omission(consents: [UUID()]).submissionID(sourceID: source) == identity)
        #expect(try original.submissionID(sourceID: UUID()) != identity)
        #expect(try Self.omission(sourceType: "HKQuantityTypeIdentifierHeight").submissionID(sourceID: source) != identity)
        #expect(try Self.omission(value: "another-native-record").submissionID(sourceID: source) != identity)
        let reasons = try [CollectionOmission.Reason(code: "mobile-input.different-refusal", location: "HKSample.value")]
        #expect(try Self.omission(reasons: reasons).submissionID(sourceID: source) != identity)
    }

    @Test
    func entryBoundsAndOrderAreCanonical() throws {
        let first = try CollectionOmission.Reason(code: "mobile-input.value-outside-domain", location: "HKSample.value")
        let second = try CollectionOmission.Reason(code: "mobile-omission.source-offset", location: "Observation.effectiveDateTime")
        let consents = [UUID(), UUID()]
        let one = try Self.omission(reasons: [second, first], consents: consents)
        let other = try Self.omission(reasons: [first, second, first], consents: consents.reversed())
        #expect(try one.canonicalBytes == other.canonicalBytes)
        for code in ["", "Upper.case", "two..dots", "trailing-", "space here"] {
            #expect(throws: DeliveryJournalError.invalidConfiguration) { try CollectionOmission.Reason(code: code, location: "HKSample") }
        }
        #expect(throws: DeliveryJournalError.invalidConfiguration) { try Self.omission(consents: []) }
        #expect(throws: DeliveryJournalError.invalidConfiguration) {
            try CollectionOmission(
                kind: .recordRefused,
                profile: "p",
                sourceTypeIdentifier: "t",
                recordSystem: "s",
                recordValue: "v",
                effectiveStart: Self.start,
                effectiveEnd: Self.start.addingTimeInterval(-1),
                reasons: [first],
                consentIDs: [UUID()]
            )
        }
    }
}


extension CollectionOmissionDeliveryTests {
    static func omission(
        value: String = "8a8e0f5e-41f3-4b7e-9d5d-9d0f6c7f8a01",
        reasons: [CollectionOmission.Reason] = [],
        consents: [UUID] = [DeliveryFixture.consentID],
        sourceType: String = "HKQuantityTypeIdentifierBodyMass"
    ) throws -> CollectionOmission {
        try CollectionOmission(
            kind: .recordRefused,
            profile: "https://example.org/StructureDefinition/synthetic",
            sourceTypeIdentifier: sourceType,
            recordSystem: DeliveryFixture.identifierRoot(DeliveryFixture.sourceID) + "/NamingSystem/healthkit-native-record",
            recordValue: value,
            effectiveStart: start.addingTimeInterval(-60),
            effectiveEnd: nil,
            reasons: reasons.isEmpty ? [.init(code: "mobile-input.value-outside-domain", location: "HKSample.value")] : reasons,
            consentIDs: consents
        )
    }

    static func stage(_ omissions: [CollectionOmission], in journal: EventDeliveryJournal, cursor: Data) async throws {
        let checkpoint = try await journal.checkpoint(for: DeliveryFixture.sourceID)
        _ = try await journal.stage(from: checkpoint, nextCursor: cursor, payloads: [], recordingDeclarations: [], omissions: omissions)
    }

    static func drainer(_ journal: EventDeliveryJournal, transport: OmissionTransport, at date: Date = start) throws -> EventDeliveryDrainer {
        try .init(
            journal: journal,
            scope: DeliveryFixture.scope,
            client: client(transport),
            fence: .init(),
            validateSession: {},
            now: { date }
        )
    }

    static func client(_ transport: OmissionTransport) throws -> Client {
        try Client(serverURL: #require(URL(string: DeliveryFixture.scope.backend)), configuration: .trove, transport: transport)
    }

    private static func downgrade(_ url: URL, to version: Int64) throws {
        let database = try DeliverySQLite(url: url)
        defer { database.close() }
        try database.transaction {
            try DeliveryFixture.removeOmissionTables(from: database)
            try database.execute("DROP TABLE pending_consent")
            try database.execute("PRAGMA user_version = \(version)")
        }
    }

    static func schemaVersion(_ url: URL) throws -> Int64 {
        let database = try DeliverySQLite(url: url)
        defer { database.close() }
        return try #require(database.query("PRAGMA user_version") { sqlite3_column_int64($0, 0) }.first)
    }
}


extension CollectionOmissionDeliveryTests {
    /// Synthetic omission receiver for the generated client.
    actor OmissionTransport: ClientTransport {
        enum Behavior: Sendable {
            /// Accepts the first members and refuses the rest with 403.
            case acceptOnly(Int)
            case status(Int, detail: String? = nil)
            case scopedReceipt(@Sendable (Components.Schemas.CollectionOmissionReceipt) -> Components.Schemas.CollectionOmissionReceipt)
            case genericClosure
            case reorderedClosures
            case wrongClosureTargets
            case mixedClosure(malformed: Bool)
            case retain(losesResponse: Bool)
            case respond(@Sendable (Components.Schemas.CollectionOmission) -> CollectionOmissionOutcome)

            static var boundClosure: Self {
                .respond {
                    var problem = $0.allTargetsClosedProblem(sourceID: DeliveryFixture.sourceID)
                    problem.title = "Synthetic title"
                    problem.detail = nil
                    return .refused(problem)
                }
            }
        }

        private var behavior: Behavior
        private(set) var paths: [String] = []
        private(set) var installationIDs: [String] = []
        private(set) var submissions: [Components.Schemas.CollectionOmissionSubmission] = []
        private(set) var receipts: [String: Components.Schemas.CollectionOmissionReceipt] = [:]
        private(set) var retainedTargets: [String: Set<String>] = [:]

        private let onSubmit: @Sendable (Components.Schemas.CollectionOmissionSubmission) async throws -> Void

        init(behavior: Behavior, onSubmit: @escaping @Sendable (Components.Schemas.CollectionOmissionSubmission) async throws -> Void = { _ in }) {
            self.behavior = behavior
            self.onSubmit = onSubmit
        }

        func configure(_ behavior: Behavior) {
            self.behavior = behavior
        }

        func send(_ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String) async throws -> (HTTPResponse, HTTPBody?) {
            let submission = try await readSubmission(request, body: body)
            submissions.append(submission)
            let results: [CollectionOmissionOutcome]
            let currentBehavior = behavior
            try await onSubmit(submission)
            switch currentBehavior {
            case let .status(code, detail):
                let problem = Components.Schemas.ProblemDetails(title: "Synthetic", status: code, detail: detail)
                return (HTTPResponse(status: .init(code: code), headerFields: [.contentType: "application/problem+json"]),
                        HTTPBody(try JSONEncoder().encode(problem)))
            case .acceptOnly(let count):
                results = submission.omissions.enumerated().map { index, omission in
                    index < count
                        ? .retained(receipt(for: omission))
                        : .refused(.init(title: "Omission Rejected", status: 403))
                }
            case .genericClosure:
                results = submission.omissions.map { _ in .refused(.init(title: "Data Collection Closed", status: 410)) }
            case .reorderedClosures:
                results = submission.omissions.reversed().map { .refused($0.allTargetsClosedProblem(sourceID: DeliveryFixture.sourceID)) }
            case .wrongClosureTargets:
                results = submission.omissions.map { omission in
                    var different = omission
                    different.consentIds = [UUID().uuidString.lowercased()]
                    return .refused(different.allTargetsClosedProblem(sourceID: DeliveryFixture.sourceID))
                }
            case .mixedClosure(let malformed):
                results = mixedResults(for: submission.omissions, malformed: malformed)
            case .retain(let losesResponse):
                results = submission.omissions.map { .retained(receipt(for: $0)) }
                if losesResponse { throw URLError(.networkConnectionLost) }
            case .respond(let respond):
                results = submission.omissions.map(respond)
            case .scopedReceipt(let transform):
                results = submission.omissions.enumerated().map { index, omission in
                    let receipt = receipt(for: omission)
                    return .retained(index == 0 ? transform(receipt) : receipt)
                }
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            return (HTTPResponse(status: .ok, headerFields: [.contentType: "application/json"]), HTTPBody(try encoder.encode(results)))
        }

        private func readSubmission(
            _ request: HTTPRequest, body: HTTPBody?
        ) async throws -> Components.Schemas.CollectionOmissionSubmission {
            let path = try #require(request.path)
            paths.append(path)
            #expect(path.hasSuffix("/omissions"))
            let installation = try #require(HTTPField.Name("Trove-Source-Installation-ID"))
            installationIDs.append(try #require(request.headerFields[installation]))
            let bytes = try await Data(collecting: try #require(body), upTo: 4 * 1024 * 1024)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .custom { decoder in
                try TroveDateTranscoder().decode(decoder.singleValueContainer().decode(String.self))
            }
            return try decoder.decode(Components.Schemas.CollectionOmissionSubmission.self, from: bytes)
        }

        private func mixedResults(
            for omissions: [Components.Schemas.CollectionOmission], malformed: Bool
        ) -> [CollectionOmissionOutcome] {
            omissions.enumerated().map { index, omission in
                if index == 1 {
                    return .refused(.init(
                        title: "Data Collection Closed", status: 410, omissionClosure: malformed ? "invalid" : nil
                    ))
                }
                return .retained(receipt(for: omission))
            }
        }

        private func receipt(for omission: Components.Schemas.CollectionOmission) -> Components.Schemas.CollectionOmissionReceipt {
            let id = omission.omissionId
            retainedTargets[id, default: []].formUnion(omission.consentIds)
            let receipt = Components.Schemas.CollectionOmissionReceipt(
                omissionId: id,
                sourceId: DeliveryFixture.sourceID.uuidString.lowercased(),
                receivedAt: receipts[id]?.receivedAt ?? Date(),
                retainedConsentIds: omission.consentIds,
                closedConsentIds: []
            )
            receipts[id] = receipt
            return receipt
        }
    }
}
