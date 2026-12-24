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
import TroveAPIServer
@testable import TroveServer
import VaporTesting


struct ClinicalAttributionTests {
    @Test
    func adoptionPreservesEarlierGrantsAndDelayedCollectionUsesItsExactConsent() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let old = try #require(try await EnrollmentConsent.find(fixture.consentIDs[0], on: app.db))
            let collectedAt = try #require(old.createdAt)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let store = ClinicalEventStore(database: app.db)
                let first = try ClinicalEventStoreTests.event(source: fixture.source, effectiveAt: collectedAt)
                _ = try await store.accept(first, sourceID: fixture.source.id, targets: [fixture.targets[0]], installation: fixture.installation)
                try await Self.publishNextRevision(fixture, on: app)
                // Publication alone does not change which consent governs collection.
                let delayed = try ClinicalEventStoreTests.event(source: fixture.source, sequence: 2, effectiveAt: collectedAt)
                let adopted = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: fixture.enrollmentIDs[0], on: app, revision: 2)
                try #require(try #require(adopted.createdAt) > collectedAt)
                _ = try await store.accept(delayed, sourceID: fixture.source.id, targets: [fixture.targets[0]], installation: fixture.installation)
                #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[0], currentOnly: false) == 2)
                let current = try ClinicalEventStoreTests.event(source: fixture.source, sequence: 3, effectiveAt: try #require(adopted.createdAt))
                await #expect {
                    try await store.accept(current, sourceID: fixture.source.id, targets: [fixture.targets[0]], installation: fixture.installation)
                } throws: { ($0 as? ServerError)?.status.code == 403 }
                let target = ClinicalEventTarget(consentID: try adopted.requireID(), outputFullURLs: ["urn:uuid:point"])
                _ = try await store.accept(current, sourceID: fixture.source.id, targets: [target], installation: fixture.installation)
                try await ClinicalEventStoreTests.expectRows(events: 3, nodes: 6, facts: 3, grants: 3, on: app.db)
            }
        }
    }

    /// Two devices of one participant, or a retry, can add the same study at once.
    @Test
    func resubmissionForASecondStudyAddsOneGrantAndNeverCopiesPayload() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let sourceID = fixture.source.id, proof = fixture.installation
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let otherID = UUID()
                _ = try await app.grove[SourceBindingService.self].registerSource(registrationID: otherID)
                let other = try SourceBindingFixture.proof(otherID)
                let store = ClinicalEventStore(database: app.db)
                let event = try ClinicalEventStoreTests.event(source: fixture.source)
                let receipt = try await store.accept(event, sourceID: sourceID, targets: [fixture.targets[0]], installation: proof)
                let targets = [fixture.targets[1]]
                async let first = store.accept(event, sourceID: sourceID, targets: targets, installation: proof)
                async let second = store.accept(event, sourceID: sourceID, targets: targets, installation: other)
                let outcomes = try await [first, second]
                #expect(outcomes[0] == outcomes[1])
                #expect(outcomes[0].eventID == receipt.eventID)
                #expect(outcomes[0].targetIntentSHA256 != receipt.targetIntentSHA256)
                try await Self.expectCustody(event: event, commands: 1, on: app)
                #expect(try await Self.attributionAudits(on: app) == 1)

                _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: fixture.enrollmentIDs[0])
                #expect(try await store.accept(event, sourceID: sourceID, targets: [fixture.targets[0]], installation: proof) == receipt)
                await #expect {
                    try await store.accept(event, sourceID: sourceID, targets: fixture.targets, installation: proof)
                } throws: { ($0 as? ServerError)?.status.code == 403 }
                try await Self.expectCustody(event: event, commands: 1, on: app)
                #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[0]) == 0)
                #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[1]) == 1)
            }
        }
    }

    /// A deleted or replaced version reaches no study that joins later. The device can end its copy.
    @Test(arguments: [true, false])
    func deletedOrReplacedVersionReachesNoFurtherStudy(deleted: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let sourceID = fixture.source.id, proof = fixture.installation
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let store = ClinicalEventStore(database: app.db)
                let event = try ClinicalRecordStoreTests.event(source: fixture.source, sequence: 1, version: "1")
                let receipt = try await store.accept(event, sourceID: sourceID, targets: [fixture.targets[0]], installation: proof)
                if deleted {
                    var retraction = try ClinicalRetractionTests.retraction(source: fixture.source)
                    retraction.retraction = .init(sourceRecordIdentifier: event.outputs[0].sourceRecordIdentifier)
                    _ = try await store.accept(retraction, sourceID: sourceID, targets: [], installation: proof)
                } else {
                    let newer = try ClinicalRecordStoreTests.event(source: fixture.source, sequence: 2, version: "2")
                    _ = try await store.accept(newer, sourceID: sourceID, targets: [fixture.targets[0]], installation: proof)
                }
                let targets = [fixture.targets[1]]
                let binding = try CollectionClosedRefusal.binding(event, sourceID: sourceID, installation: proof, targets: targets)
                await #expect {
                    try await store.accept(event, sourceID: sourceID, targets: targets, installation: proof)
                } throws: { ($0 as? ServerError)?.status == .gone && ($0 as? ServerError)?.eventClosure == binding }
                #expect(try await Self.commandCount(on: app) == 0)
                #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[1], currentOnly: false) == 0)
                #expect(try await store.accept(event, sourceID: sourceID, targets: [fixture.targets[0]], installation: proof) == receipt)
            }
        }
    }

    @Test
    func closedStudyReceivesNoStoredRecord() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let sourceID = fixture.source.id, proof = fixture.installation
            let store = ClinicalEventStore(database: app.db)
            let event = try ClinicalEventStoreTests.event(source: fixture.source)
            _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await store.accept(event, sourceID: sourceID, targets: [fixture.targets[0]], installation: proof)
            }
            try await StudyLifecycleFixture.closeDataCollection(fixture.studyIDs[1], on: app.db)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                await #expect {
                    try await store.accept(event, sourceID: sourceID, targets: [fixture.targets[1]], installation: proof)
                } throws: { ($0 as? ServerError)?.status == .gone && ($0 as? ServerError)?.eventClosure != nil }
            }
            try await ClinicalEventStoreTests.expectRows(events: 1, nodes: 2, facts: 1, grants: 1, on: app.db)
            #expect(try await Self.commandCount(on: app) == 0)
        }
    }

    @Test
    func consentStartingAfterCollectionCannotAcquireAStoredEvent() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app, consentCount: 1)
            let consent = try #require(try await EnrollmentConsent.find(fixture.consentIDs[0], on: app.db))
            let event = try ClinicalEventStoreTests.event(source: fixture.source, effectiveAt: try #require(consent.createdAt))
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await ClinicalEventStore(database: app.db).accept(
                    event, sourceID: fixture.source.id, targets: [fixture.targets[0]], installation: fixture.installation
                )
                let later = try await ClinicalEventStoreTests.acceptConsent(enrollmentID: fixture.enrollmentIDs[1], on: app)
                let target = ClinicalEventTarget(consentID: try later.requireID(), outputFullURLs: ["urn:uuid:point"])
                await #expect {
                    try await ClinicalEventStore(database: app.db).accept(
                        event,
                        sourceID: fixture.source.id,
                        targets: [target],
                        installation: fixture.installation
                    )
                } throws: { ($0 as? ServerError)?.status.code == 403 }
                try await ClinicalEventStoreTests.expectRows(events: 1, nodes: 2, facts: 1, grants: 1, on: app.db)
                #expect(try await Self.commandCount(on: app) == 0)
            }
        }
    }

    @Test
    func onlySelectedOutputsReceiveGrantsAndAResubmissionCanSelectACompanion() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let event = try ClinicalRecordStoreTests.event(source: fixture.source, sequence: 1, version: "1", outputs: ["primary", "secondary"])
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let store = ClinicalEventStore(database: app.db)
                _ = try await store.accept(
                    event, sourceID: fixture.source.id, targets: [fixture.targets[0]], installation: fixture.installation
                )
                #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[0]) == 1)
                #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[1]) == 0)
                let target = ClinicalEventTarget(consentID: fixture.consentIDs[1], outputFullURLs: ["urn:point:secondary"])
                _ = try await store.accept(event, sourceID: fixture.source.id, targets: [target], installation: fixture.installation)
                #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[0]) == 1)
                #expect(try await store.effectiveGrantCount(studyID: fixture.studyIDs[1]) == 1)
                try await ClinicalEventStoreTests.expectRows(events: 1, nodes: 3, facts: 2, grants: 2, on: app.db)
            }
        }
    }

    @Test
    func failedAuditRollsBackLateGrantAndCommandWithoutTouchingCustody() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                let event = try ClinicalEventStoreTests.event(source: fixture.source)
                _ = try await ClinicalEventStore(database: app.db).accept(
                    event, sourceID: fixture.source.id, targets: [fixture.targets[0]], installation: fixture.installation
                )
                try await TestDatabase.rejectAuditInserts(on: app.db)
                await #expect(throws: (any Error).self) {
                    try await ClinicalEventStore(database: app.db).accept(
                        event,
                        sourceID: fixture.source.id,
                        targets: [fixture.targets[1]],
                        installation: fixture.installation
                    )
                }
                try await ClinicalEventStoreTests.expectRows(events: 1, nodes: 2, facts: 1, grants: 1, on: app.db)
                #expect(try await Self.commandCount(on: app) == 0)
            }
        }
    }
}


extension ClinicalAttributionTests {
    private static func publishNextRevision(_ fixture: ClinicalEventStoreTests.Fixture, on app: Application) async throws {
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.researcher) {
            try await PublishedStudyFixtures.createNextClinicalRevision(on: app.db, studyId: fixture.studyIDs[0])
        }
    }

    private static func commandCount(on app: Application) async throws -> Int {
        let sql = try #require(app.db as? any SQLDatabase)
        let row = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM clinical_attribution_commands").first())
        return try row.decode(column: "count", as: Int.self)
    }

    private static func attributionAudits(on app: Application) async throws -> Int {
        let sql = try #require(app.db as? any SQLDatabase)
        let row = try #require(try await sql.raw("SELECT COUNT(*) AS count FROM audit_events WHERE action = 'clinical.event.attributed'").first())
        return try row.decode(column: "count", as: Int.self)
    }

    private static func expectCustody(event: ValidatedExchangeEvent, commands: Int, on app: Application) async throws {
        try await ClinicalEventStoreTests.expectRows(events: 1, nodes: 2, facts: 1, grants: 2, on: app.db)
        #expect(try await commandCount(on: app) == commands)
        let sql = try #require(app.db as? any SQLDatabase)
        let row = try #require(try await sql.raw("SELECT raw_bytes FROM clinical_events").first())
        #expect(try row.decode(column: "raw_bytes", as: Data.self) == event.rawBytes)
    }
}
