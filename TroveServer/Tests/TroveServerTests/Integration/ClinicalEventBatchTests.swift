//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


/// Real persistence with a synthetic validation transport; not full-IG acceptance evidence.
struct ClinicalEventBatchTests {
    @Test
    func partialSuccessAndExactReplaySurviveReopening() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let bytes = try LocalPointEventFixture.bytes(source: fixture.source)
            let conflict = try Self.changedSubmission(bytes, fixture: fixture)
            let second = try Self.submission(LocalPointEventFixture.bytes(source: fixture.source, sequence: 2), fixture: fixture)
            let missingConsent = Components.Schemas.EventSubmission(eventBase64: second.eventBase64, targets: [
                .init(consentId: UUID().uuidString, outputFullUrls: second.targets[0].outputFullUrls)
            ])
            let first = try Self.submission(bytes, fixture: fixture)
            let submissions = [first, .init(eventBase64: "not-base64", targets: []), conflict, missingConsent, second]
            let outcomes = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = TestApp.clinicalService(database: app.db, validator: Self.validator())
                return try await service.acceptBatch(submissions, sourceID: fixture.source.id, installation: fixture.installation)
            }
            #expect(outcomes.count == 5)
            guard case .EventReceipt(let receipt) = outcomes[0], case .EventReceipt = outcomes[4] else {
                Issue.record("Independent valid members were not admitted")
                return
            }
            #expect(receipt.payloadSHA256 == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
            #expect(outcomes[1].problemStatus == 400)
            #expect(outcomes[2].problemStatus == 409)
            #expect(outcomes[3].problemStatus == 404)
            try await ClinicalEventStoreTests.expectRows(events: 2, nodes: 2 * receipt.nodeCount, facts: 2, grants: 4, on: app.db)
            try await TestDatabase.withRestartedApplication(app) { reopened in
                try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    let service = TestApp.clinicalService(database: reopened.db, validator: Self.validator())
                    let replay = try await service.acceptBatch(submissions, sourceID: fixture.source.id, installation: fixture.installation)
                    #expect(replay[0] == outcomes[0])
                    #expect(replay[4] == outcomes[4])
                    #expect(replay[1].problemStatus == 400)
                    #expect(replay[2].problemStatus == 409)
                    // The later member stored the record, so this one asks to add a study and names an unknown consent.
                    #expect(replay[3].problemStatus == 404)
                    try await ClinicalEventStoreTests.expectRows(events: 2, nodes: 2 * receipt.nodeCount, facts: 2, grants: 4, on: reopened.db)
                }
            }
        }
    }

    /// Another replica accepted the consent with a clock that runs a minute ahead of this server.
    @Test
    func consentAheadOfTheServerClockDefersTheUnchangedRecord() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let consent = try #require(try await EnrollmentConsent.find(fixture.consentIDs[0], on: app.db))
            let accepted = try #require(consent.createdAt)
            let submission = try Self.submission(LocalPointEventFixture.bytes(source: fixture.source), fixture: fixture)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = TestApp.clinicalService(database: app.db, validator: Self.validator())
                try await Self.setAcceptance(Date().addingTimeInterval(60), consent: fixture.consentIDs[0], on: app.db)
                let deferred = try await service.acceptBatch([submission], sourceID: fixture.source.id, installation: fixture.installation)
                #expect(deferred.map(\.problemStatus) == [503])
                try await ClinicalEventStoreTests.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)

                try await Self.setAcceptance(Date().addingTimeInterval(600), consent: fixture.consentIDs[0], on: app.db)
                let refused = try await service.acceptBatch([submission], sourceID: fixture.source.id, installation: fixture.installation)
                #expect(refused.map(\.problemStatus) == [403])
                try await ClinicalEventStoreTests.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)

                // The original time stands for a server clock that has caught up with the consent.
                try await Self.setAcceptance(accepted, consent: fixture.consentIDs[0], on: app.db)
                let admitted = try await service.acceptBatch([submission], sourceID: fixture.source.id, installation: fixture.installation)
                guard case .EventReceipt(let receipt) = admitted.first else {
                    Issue.record("The unchanged record was not admitted once the clock reached the consent")
                    return
                }
                try await ClinicalEventStoreTests.expectRows(events: 1, nodes: receipt.nodeCount, facts: 1, grants: 2, on: app.db)
            }
        }
    }

    @Test
    func maximumBatchOfExactRetriesKeepsOneEvent() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let submission = try Self.submission(LocalPointEventFixture.bytes(source: fixture.source), fixture: fixture)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let results = try await TestApp.clinicalService(database: app.db, validator: Self.validator())
                    .acceptBatch(Array(repeating: submission, count: 16), sourceID: fixture.source.id, installation: fixture.installation)
                #expect(results.count == 16)
                guard case .EventReceipt(let receipt) = results[0] else {
                    Issue.record("Maximum supported batch was rejected")
                    return
                }
                #expect(Set(results).count == 1)
                try await ClinicalEventStoreTests.expectRows(events: 1, nodes: receipt.nodeCount, facts: 1, grants: 2, on: app.db)
            }
        }
    }

    @Test
    func cancellationPreservesCommittedPrefixAndStopsRemainingMembers() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let submissions = try (1...3).map { sequence in
                try Self.submission(LocalPointEventFixture.bytes(source: fixture.source, sequence: UInt64(sequence)), fixture: fixture)
            }
            let calls = ValidationCalls()
            let validator = FHIRValidationClient(expectedIdentity: Self.identity) { bytes in
                if await calls.next() == 2 { throw CancellationError() }
                return try Self.reply(bytes)
            }
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = TestApp.clinicalService(database: app.db, validator: validator)
                await #expect(throws: CancellationError.self) {
                    try await service.acceptBatch(submissions, sourceID: fixture.source.id, installation: fixture.installation)
                }
                #expect(await calls.invocations == 2)
                let recovered = try await TestApp.clinicalService(database: app.db, validator: Self.validator())
                    .accept(submission: submissions[0], sourceID: fixture.source.id, installation: fixture.installation)
                try await ClinicalEventStoreTests.expectRows(events: 1, nodes: recovered.nodeCount, facts: 1, grants: 2, on: app.db)
            }
        }
    }

    @Test(arguments: [0, 17])
    func invalidMemberCountFailsBeforeSourceLookup(count: Int) async throws {
        try await TestApp.withApp { app, _ in
            await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let service = TestApp.clinicalService(database: app.db, validator: Self.validator())
                await #expect {
                    try await service.acceptBatch(
                        Array(repeating: .init(eventBase64: "e30=", targets: []), count: count),
                        sourceID: UUID(),
                        installation: SourceBindingFixture.proof(UUID())
                    )
                } throws: { ($0 as? ServerError)?.status.code == 400 }
            }
        }
    }

    @Test
    func aggregateOverflowFailsBeforeSourceLookup() async throws {
        try await TestApp.withApp { app, _ in
            let encoded = Data(repeating: 32, count: 3 * 1024 * 1024).base64EncodedString()
            let member = Components.Schemas.EventSubmission(eventBase64: encoded, targets: [])
            await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                await #expect {
                    try await TestApp.clinicalService(database: app.db, validator: Self.validator()).acceptBatch(
                        [member, member], sourceID: UUID(), installation: SourceBindingFixture.proof(UUID())
                    )
                } throws: { ($0 as? ServerError)?.status.code == 413 }
            }
        }
    }

    @Test
    func foreignSourceCannotReachValidation() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let foreign = AuthContext(
                issuer: TestApp.issuer,
                subject: "another-participant",
                email: "other@example.test",
                roles: [TestApp.participantRole],
                groups: [],
                researcherRole: TestApp.researcherRole,
                participantRole: TestApp.participantRole
            )
            let calls = ValidationCalls()
            let validator = FHIRValidationClient(expectedIdentity: Self.identity) { bytes in
                _ = await calls.next()
                return try Self.reply(bytes)
            }
            await AuthContext.$current.withValue(foreign) {
                await #expect {
                    try await TestApp.clinicalService(database: app.db, validator: validator)
                        .acceptBatch([.init(eventBase64: "e30=", targets: [])], sourceID: fixture.source.id, installation: fixture.installation)
                } throws: { ($0 as? ServerError)?.status.code == 404 }
            }
            #expect(await calls.invocations == 0)
        }
    }

    @Test
    func transportFailureIsSanitizedAndDoesNotDiscardLaterMembers() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let submission = try Self.submission(LocalPointEventFixture.bytes(source: fixture.source), fixture: fixture)
            let calls = ValidationCalls()
            let validator = FHIRValidationClient(expectedIdentity: Self.identity) { bytes in
                if await calls.next() == 1 { throw ServerError.internalServerError("private-payload-and-token") }
                return try Self.reply(bytes)
            }
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let outcomes = try await TestApp.clinicalService(database: app.db, validator: validator)
                    .acceptBatch([submission, submission], sourceID: fixture.source.id, installation: fixture.installation)
                #expect(outcomes[0].problemStatus == 503)
                guard case .EventReceipt = outcomes[1] else {
                    Issue.record("Later member was not admitted")
                    return
                }
                #expect(!String(decoding: try JSONEncoder().encode(outcomes), as: UTF8.self).contains("private-payload-and-token"))
            }
        }
    }
}


extension ClinicalEventBatchTests {
    private actor ValidationCalls {
        private(set) var invocations = 0
        func next() -> Int { invocations += 1; return invocations }
    }

    private static let identity = "sha256:" + String(repeating: "a", count: 64)

    /// No product route changes an accepted time. Restore the append-only trigger before committing.
    static func setAcceptance(_ date: Date, consent: UUID, on database: any Database) async throws {
        try await database.transaction { transaction in
            let sql = try #require(transaction as? any SQLDatabase)
            let update: SQLQueryString = "UPDATE enrollment_consents SET created_at = \(bind: date) WHERE id = \(bind: consent)"
            if transaction is any PostgresDatabase {
                try await sql.raw("ALTER TABLE enrollment_consents DISABLE TRIGGER enrollment_consents_no_mutation").run()
                try await sql.raw(update).run()
                try await sql.raw("ALTER TABLE enrollment_consents ENABLE TRIGGER enrollment_consents_no_mutation").run()
            } else {
                try #require(transaction is any SQLiteDatabase)
                let trigger = "enrollment_consents_no_update"
                let row = try #require(try await sql.raw("SELECT sql FROM sqlite_master WHERE type = 'trigger' AND name = \(bind: trigger)").first())
                let definition = try row.decode(column: "sql", as: String.self)
                try await sql.raw("DROP TRIGGER \(ident: trigger)").run()
                try await sql.raw(update).run()
                try await sql.raw("\(unsafeRaw: definition)").run()
            }
        }
    }

    static func validator(beforeValidation: @escaping @Sendable () async throws -> Void = {}) -> FHIRValidationClient {
        .init(expectedIdentity: identity) { bytes in
            try await beforeValidation()
            return try reply(bytes)
        }
    }

    private static func reply(_ bytes: Data) throws -> (Int, Data) {
        (200, try JSONSerialization.data(withJSONObject: [
            "valid": true,
            "sha256": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
            "contractRevision": FHIRValidationClient.contractRevision,
            "validatorIdentity": identity
        ]))
    }

    private static func changedSubmission(_ bytes: Data, fixture: ClinicalEventStoreTests.Fixture) throws -> Components.Schemas.EventSubmission {
        let changed = try #require(String(data: bytes, encoding: .utf8)).replacingOccurrences(of: "\"value\":72", with: "\"value\":73")
        return try submission(Data(changed.utf8), fixture: fixture)
    }

    static func submission(_ bytes: Data, fixture: ClinicalEventStoreTests.Fixture) throws -> Components.Schemas.EventSubmission {
        let event = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: "framing-test-only")
        return .init(eventBase64: bytes.base64EncodedString(), targets: fixture.targets(for: event).map {
            .init(consentId: $0.consentID.uuidString, outputFullUrls: $0.outputFullURLs)
        })
    }
}


extension Components.Schemas.EventBatchResult {
    var problemStatus: Int? {
        guard case .ProblemDetails(let problem) = self else {
            return nil
        }
        return problem.status
    }
}
