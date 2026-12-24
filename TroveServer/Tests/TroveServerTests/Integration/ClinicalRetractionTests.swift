//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer


/// Actual transactions with synthetic admitted projections; graph/HTTP validation is separate.
struct ClinicalRetractionTests {
    @Test(arguments: [[1, 2, 3], [2, 1, 3], [3, 2, 1], [3, 1, 2], [1, 3, 2], [2, 3, 1]])
    func tombstoneSuppressesEveryVersionInAnyArrivalOrderAndAfterReopening(order: [Int]) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let sourceID = fixture.source.id, proof = fixture.installation
            let events = try [
                ClinicalRecordStoreTests.event(source: fixture.source, sequence: 1, version: "1"),
                ClinicalRecordStoreTests.event(source: fixture.source, sequence: 2, version: "2"),
                Self.retraction(source: fixture.source)
            ]
            let receipts = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let store = ClinicalEventStore(database: app.db)
                var receipts: [Int: ClinicalEventReceipt] = [:]
                for index in order {
                    let event = events[index - 1]
                    let targets = index == 3 ? [] : fixture.targets(for: event, studies: [0])
                    receipts[index] = try await store.accept(event, sourceID: sourceID, targets: targets, installation: proof)
                    if receipts[3] != nil { #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[0]) == 0) }
                    #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[1]) == 0)
                }
                return receipts
            }
            try await TestDatabase.withRestartedApplication(app) { reopened in
                try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    let store = ClinicalEventStore(database: reopened.db)
                    for index in order {
                        let event = events[index - 1]
                        let replay = try await store.accept(
                            event, sourceID: sourceID, targets: index == 3 ? [] : fixture.targets(for: event, studies: [0]), installation: proof
                        )
                        #expect(replay == receipts[index])
                    }
                    #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[0]) == 0)
                    #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[0], currentOnly: false) == 0)
                    try await ClinicalEventStoreTests.expectRows(events: 3, nodes: 5, facts: 2, grants: 2, on: reopened.db)
                    #expect(try await Self.count("clinical_record_retractions", on: reopened.db) == 1)
                }
            }
        }
    }

    @Test
    func retractionSuppressesAllOutputsButDoesNotCrossSourceBindings() async throws {
        try await TestApp.withApp { app, _ in
            let requirements = [SourceRepositoryKind.healthKit, .sensorKit].map(SourceBindingFixture.requirement)
            let fixture = try await ClinicalEventStoreTests.prepare(on: app, requirements: [requirements, requirements])
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let otherInstallationID = UUID()
                let other = try await SourceBindingService(database: app.db).registerSource(
                    registrationID: otherInstallationID, repositoryKind: .sensorKit
                )
                let store = ClinicalEventStore(database: app.db)
                let first = try ClinicalRecordStoreTests.event(source: fixture.source, sequence: 1, version: "1", outputs: ["primary", "secondary"])
                let second = try ClinicalRecordStoreTests.event(source: other, sequence: 1, version: "1")
                _ = try await store.accept(
                    first, sourceID: fixture.source.id, targets: fixture.targets(for: first), installation: fixture.installation
                )
                _ = try await store.accept(
                    second, sourceID: other.id, targets: fixture.targets(for: second), installation: SourceBindingFixture.proof(otherInstallationID)
                )
                _ = try await store.accept(
                    Self.retraction(source: fixture.source), sourceID: fixture.source.id, targets: [], installation: fixture.installation
                )
                for study in fixture.studyIDs { #expect(try await store.effectiveGrantCount(studyID: study) == 1) }
                try await ClinicalEventStoreTests.expectRows(events: 3, nodes: 6, facts: 3, grants: 6, on: app.db)
            }
        }
    }

    @Test(arguments: [true, false])
    func retractionDoesNotReserveAnotherRecordsOutputIdentity(retractionFirst: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let active = try ClinicalRecordStoreTests.event(source: fixture.source, sequence: 1, version: "1", record: "contradiction")
            let retraction = try Self.retraction(source: fixture.source)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let store = ClinicalEventStore(database: app.db)
                _ = try await store.accept(
                    retractionFirst ? retraction : active,
                    sourceID: fixture.source.id,
                    targets: retractionFirst ? [] : fixture.targets,
                    installation: fixture.installation
                )
                #expect(try await Self.count("clinical_output_bindings", on: app.db) == (retractionFirst ? 0 : 1))
                _ = try await store.accept(
                    retractionFirst ? active : retraction,
                    sourceID: fixture.source.id,
                    targets: retractionFirst ? fixture.targets : [],
                    installation: fixture.installation
                )
                #expect(try await Self.count("clinical_events", on: app.db) == 2)
                #expect(try await Self.count("clinical_source_records", on: app.db) == 2)
                #expect(try await Self.count("clinical_output_bindings", on: app.db) == 1)
                #expect(try await Self.count("clinical_record_retractions", on: app.db) == 1)
                #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[0]) == 1)
            }
        }
    }

    /// An omission neither suppresses an accepted record nor counts as its retraction,
    /// and a retraction leaves the omission evidence unchanged without creating any.
    @Test
    func retractionAndOmissionStaySeparate() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let record = try ClinicalRecordStoreTests.event(source: fixture.source, sequence: 1, version: "1")
            _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await ClinicalEventStore(database: app.db).accept(
                    record, sourceID: fixture.source.id, targets: fixture.targets(for: record), installation: fixture.installation
                )
            }
            let omission = CollectionOmissionTests.omission(source: fixture.source, consents: fixture.consentIDs)
            let receipt = try #require(try await CollectionOmissionTests.submit([omission], fixture: fixture, on: app).first?.receipt)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let store = ClinicalEventStore(database: app.db)
                for study in fixture.studyIDs { #expect(try await store.effectiveGrantCount(studyID: study) == 1) }
                #expect(try await Self.count("clinical_record_retractions", on: app.db) == 0)
                _ = try await store.accept(
                    Self.retraction(source: fixture.source), sourceID: fixture.source.id, targets: [], installation: fixture.installation
                )
                for study in fixture.studyIDs { #expect(try await store.effectiveGrantCount(studyID: study) == 0) }
            }
            #expect(try await Self.count("clinical_record_retractions", on: app.db) == 1)
            #expect(try await Self.count("collection_omissions", on: app.db) == 1)
            #expect(try await Self.count("collection_omission_targets", on: app.db) == 2)
            #expect(try await CollectionOmissionTests.auditCount("collection.omission.accepted", on: app) == 1)
            #expect(try await CollectionOmissionTests.submit([omission], fixture: fixture, on: app).first?.receipt == receipt)
        }
    }

    @Test
    func withdrawalDoesNotBlockRestrictionButRevocationDoes() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                for id in fixture.enrollmentIDs { _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: id) }
                let store = ClinicalEventStore(database: app.db)
                _ = try await store.accept(
                    Self.retraction(source: fixture.source), sourceID: fixture.source.id, targets: [], installation: fixture.installation
                )
                _ = try await SourceBindingService(database: app.db).revoke(id: fixture.source.id)
                await #expect {
                    try await store.accept(
                        Self.retraction(source: fixture.source, sequence: 4),
                        sourceID: fixture.source.id,
                        targets: [],
                        installation: fixture.installation
                    )
                } throws: { ($0 as? ServerError)?.status.code == 409 }
                try await ClinicalEventStoreTests.expectRows(events: 1, nodes: 1, facts: 0, grants: 0, on: app.db)
            }
        }
    }

    @Test
    func concurrentRetractionAndDifferentRecordCannotReserveEachOthersIdentities() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let store = ClinicalEventStore(database: app.db)
                let active = try ClinicalRecordStoreTests.event(source: fixture.source, sequence: 1, version: "1", record: "contradiction")
                async let first = Self.attempt(
                    store, event: active, sourceID: fixture.source.id, targets: fixture.targets, installation: fixture.installation
                )
                async let second = Self.attempt(
                    store,
                    event: Self.retraction(source: fixture.source),
                    sourceID: fixture.source.id,
                    targets: [],
                    installation: fixture.installation
                )
                let outcomes = try await [first, second]
                #expect(outcomes.allSatisfy { $0 })
                #expect(try await Self.count("clinical_events", on: app.db) == 2)
                #expect(try await Self.count("clinical_output_bindings", on: app.db) == 1)
                #expect(try await Self.count("clinical_source_records", on: app.db) == 2)
                #expect(try await Self.count("clinical_record_retractions", on: app.db) == 1)
                #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[0]) == 1)
            }
        }
    }

    @Test
    func foreignParticipantCannotRetractAnOwnedSource() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let foreign = AuthContext(
                issuer: TestApp.issuer,
                subject: "foreign",
                email: "foreign@example.test",
                roles: [TestApp.participantRole],
                groups: [],
                researcherRole: TestApp.researcherRole,
                participantRole: TestApp.participantRole
            )
            await AuthContext.$current.withValue(foreign) {
                await #expect {
                    try await ClinicalEventStore(database: app.db).accept(
                        Self.retraction(source: fixture.source), sourceID: fixture.source.id, targets: [], installation: fixture.installation
                    )
                } throws: { ($0 as? ServerError)?.status.code == 404 }
            }
            #expect(try await Self.count("clinical_events", on: app.db) == 0)
        }
    }

    @Test
    func tombstoneIsAppendOnlyAndCannotBeClaimedByAnActiveEvent() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let store = ClinicalEventStore(database: app.db)
                _ = try await store.accept(
                    ClinicalRecordStoreTests.event(source: fixture.source, sequence: 1, version: "1"),
                    sourceID: fixture.source.id,
                    targets: fixture.targets,
                    installation: fixture.installation
                )
                _ = try await store.accept(
                    Self.retraction(source: fixture.source), sourceID: fixture.source.id, targets: [], installation: fixture.installation
                )
            }
            let sql = try #require(app.db as? any SQLDatabase)
            for statement in ["UPDATE clinical_record_retractions SET kind = kind", "DELETE FROM clinical_record_retractions"] {
                await #expect { try await sql.raw("\(unsafeRaw: statement)").run() }
                    throws: { ($0 as? any DatabaseError)?.isConstraintFailure == true }
            }
            await #expect {
                try await sql.raw("""
                    INSERT INTO clinical_record_retractions (event_id, source_id, record_id, kind)
                    SELECT event_id, source_id, record_id, 'retraction' FROM clinical_point_facts
                    """)
                    .run()
            } throws: { ($0 as? any DatabaseError)?.isConstraintFailure == true }
            #expect(try await Self.count("clinical_record_retractions", on: app.db) == 1)
        }
    }
}


extension ClinicalRetractionTests {
    private static func attempt(
        _ store: ClinicalEventStore,
        event: ValidatedExchangeEvent,
        sourceID: UUID,
        targets: [ClinicalEventTarget],
        installation: SourceInstallationProof
    ) async throws -> Bool {
        do {
            _ = try await store.accept(event, sourceID: sourceID, targets: targets, installation: installation)
            return true
        } catch let error as ServerError where error.status.code == 409 {
            return false
        }
    }

    static func retraction(
        source: SourceBinding, sequence: Int = 3, record: ValidatedExchangeEvent.Identifier? = nil
    ) throws -> ValidatedExchangeEvent {
        let base = try ClinicalRecordStoreTests.event(source: source, sequence: sequence, version: nil, writer: nil)
        let system = base.eventIdentifierSystem.replacingOccurrences(of: "grove-record-version-v0", with: "grove-record-retraction-v0")
        return .init(
            rawBytes: base.rawBytes,
            recorded: base.recorded,
            validatorIdentity: base.validatorIdentity,
            eventIdentifierSystem: system,
            eventIdentifierValue: base.eventIdentifierValue,
            deploymentIdentifiers: .init(systems: [.recordRetraction: [system]]),
            participants: [],
            nodes: [.init(ordinal: 0, fullURL: "urn:uuid:retraction", resourceType: "Provenance")],
            outputs: [],
            retraction: .init(
                sourceRecordIdentifier: record ?? base.outputs[0].sourceRecordIdentifier
            )
        )
    }

    private static func count(_ table: String, on database: any Database) async throws -> Int {
        let sql = try #require(database as? any SQLDatabase)
        let row = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM \(ident: table)").first())
        return try row.decode(column: "count", as: Int.self)
    }

    @Test
    func lifecycleKindCannotBypassCollectionOrCreateGrants() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let store = ClinicalEventStore(database: app.db)
                await #expect {
                    try await store.accept(
                        ClinicalEventStoreTests.event(source: fixture.source),
                        sourceID: fixture.source.id,
                        targets: [],
                        installation: fixture.installation
                    )
                } throws: { ($0 as? ServerError)?.status.code == 400 }
                await #expect {
                    try await store.accept(
                        Self.retraction(source: fixture.source),
                        sourceID: fixture.source.id,
                        targets: fixture.targets,
                        installation: fixture.installation
                    )
                } throws: { ($0 as? ServerError)?.status.code == 400 }
                try await ClinicalEventStoreTests.expectRows(events: 0, nodes: 0, facts: 0, grants: 0, on: app.db)
            }
        }
    }

    @Test
    func auditFailureLeavesNoTombstoneOrIdentityReservation() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await TestDatabase.rejectAuditInserts(on: app.db)
            await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                await #expect(throws: (any Error).self) {
                    try await ClinicalEventStore(database: app.db).accept(
                        Self.retraction(source: fixture.source), sourceID: fixture.source.id, targets: [], installation: fixture.installation
                    )
                }
            }
            let tables = [
                "clinical_events", "clinical_source_records", "clinical_record_events", "clinical_output_bindings", "clinical_record_retractions"
            ]
            for table in tables {
                #expect(try await Self.count(table, on: app.db) == 0)
            }
        }
    }
}
