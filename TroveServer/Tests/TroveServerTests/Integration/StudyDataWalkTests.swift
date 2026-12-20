//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentPostgresDriver
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


/// Study data pages walk a study's grants in page order; export capture selects its events once.
/// Both must select exactly what a complete query over the study's eligible outputs selects.
struct StudyDataWalkTests {
    @Test
    func observationFiltersApplyToPagingAndItsDisclosureFence() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let event = try await StudyDataFixture.accept(fixture, on: app, sequence: 100, recordID: "filtered-one")
            try await StudyDataFixture.accept(fixture, on: app, sequence: 101, recordID: "filtered-two")
            let output = try #require(event.outputs.first)
            let coding = StudyDataQuery.ObservationFilter.Coding(system: output.codeSystem, code: output.code)
            let filter = StudyDataQuery.ObservationFilter(repository: fixture.source.repositoryKind, coding: coding)
            let otherSource = StudyDataQuery.ObservationFilter(repository: .withings, coding: coding)
            let otherSystem = StudyDataQuery.ObservationFilter(coding: .init(system: "urn:example:codes", code: output.code))
            let study = fixture.studyIDs[0]
            try await app.db.transaction { database in
                let query = StudyDataQuery(database: database)
                let first = try await query.page(studyID: study, limit: 1, filter: filter)
                let cursor = try #require(first.nextBefore)
                let second = try await query.page(studyID: study, before: cursor, limit: 1, filter: filter)
                #expect(first.outputs.count == 1 && second.outputs.count == 1 && second.nextBefore == nil)
                #expect(first.outputs.first?.nodeID != second.outputs.first?.nodeID)
                #expect(try await query.fence(first, studyID: study).page.outputs == first.outputs)
                #expect(try await query.page(studyID: study, filter: otherSource).outputs.isEmpty)
                #expect(try await query.page(studyID: study, filter: otherSystem).outputs.isEmpty)
                await #expect {
                    try await query.page(studyID: study, before: cursor, filter: otherSystem)
                } throws: { ($0 as? ServerError)?.status.code == 400 }
                let wrongFilter = StudyDataQuery.Page(outputs: first.outputs, nextBefore: cursor, filter: otherSource)
                await #expect { try await query.fence(wrongFilter, studyID: study) } throws: { ($0 as? ServerError)?.status.code == 409 }
            }
        }
    }

    @Test
    func pagesMatchTheCompleteSelectionAtEveryBoundary() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            var events: [ValidatedExchangeEvent] = []
            for index in 0..<9 {
                // Only the first two events enter the second study, which stays small next to the first one.
                events.append(try await StudyDataFixture.accept(
                    fixture, on: app, sequence: UInt64(100 + index), recordID: "walk-\(index)", studies: index < 2 ? [0, 1] : [0]
                ))
            }
            let several = try ClinicalRecordStoreTests.event(
                source: fixture.source, sequence: 300, version: "1", record: "walk-several", outputs: ["first", "second", "third"]
            )
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await ClinicalEventStore(database: app.db).accept(
                    several, sourceID: fixture.source.id, targets: fixture.targets(for: several, studies: [0]), installation: fixture.installation
                )
            }
            try await StudyDataFixture.retract(events[4], fixture: fixture, on: app, sequence: 400)
            let query = StudyDataQuery(database: app.db)
            for (study, versions) in [(0, StudyDataQuery.Versions.current), (0, .history), (1, .current)] {
                let expected = try await Self.reference(studyID: fixture.studyIDs[study], versions: versions, on: app.db)
                #expect(expected.count == (study == 0 ? 11 : 2))
                for limit in [1, 2, 3, 100] {
                    let walked = try await Self.walk(query, studyID: fixture.studyIDs[study], versions: versions, limit: limit)
                    #expect(walked == expected)
                }
            }
        }
    }

    @Test
    func withdrawalAndRetractionBetweenPagesApplyToLaterPages() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            var events: [ValidatedExchangeEvent] = []
            for index in 0..<4 {
                events.append(try await StudyDataFixture.accept(fixture, on: app, sequence: UInt64(100 + index), recordID: "walk-\(index)"))
            }
            let query = StudyDataQuery(database: app.db), study = fixture.studyIDs[0]
            let first = try await query.page(studyID: study, limit: 1)
            let cursor = try #require(first.nextBefore)
            // The newest event comes first, so retracting the oldest one removes it only from later pages.
            try await StudyDataFixture.retract(events[0], fixture: fixture, on: app, sequence: 400)
            let rest = try await query.page(studyID: study, before: cursor, limit: 100)
            #expect(first.outputs.count == 1 && rest.outputs.count == 2 && rest.nextBefore == nil)
            #expect(try await Self.reference(studyID: study, versions: .current, on: app.db) == (first.outputs + rest.outputs).map(\.nodeID))
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: fixture.enrollmentIDs[0])
            }
            await #expect { try await query.page(studyID: study, before: cursor) } throws: { ($0 as? ServerError)?.status.code == 400 }
            #expect(try await query.page(studyID: study).outputs.isEmpty)
            #expect(try await query.page(studyID: fixture.studyIDs[1], limit: 100).outputs.count == 3)
        }
    }

    @Test
    func grantsKeepTheirEventsIdentityAndReceiptTime() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let single = try await StudyDataFixture.accept(fixture, on: app, sequence: 100, recordID: "walk-0", studies: [0])
            // Received one second after `single`, so the second rejected insert differs from it only in the receipt time.
            let shared = try await Self.receiving(secondsAfterLatest: 1, on: app) {
                try await StudyDataFixture.accept(fixture, on: app, sequence: 101, recordID: "walk-1")
            }
            let sql = try #require(app.db as? any SQLDatabase)
            let node = try await Self.grantedNode(of: single, on: app.db)
            let other = try await Self.grantedNode(of: shared, on: app.db)
            // A valid second-study authority for the node, so only the copied event columns decide the insert.
            let insert = { (event: SQLQueryString, receivedAt: SQLQueryString) in
                try await sql.raw("""
                    INSERT INTO study_data_grants (id, node_id, source_id, participant_id, study_id, enrollment_id,
                        consent_id, publication_id, revision, accepted_at, event_id, received_at)
                    SELECT \(bind: UUID()), mine.node_id, mine.source_id, mine.participant_id, g.study_id, g.enrollment_id,
                        g.consent_id, g.publication_id, g.revision, g.accepted_at, \(event), \(receivedAt)
                    FROM study_data_grants mine, study_data_grants g
                    WHERE mine.node_id = \(bind: node) AND g.node_id = \(bind: other) AND g.study_id = \(bind: fixture.studyIDs[1])
                    """)
                    .run()
            }
            for (event, receivedAt) in [("g.event_id", "g.received_at"), ("mine.event_id", "g.received_at")] as [(SQLQueryString, SQLQueryString)] {
                await #expect { try await insert(event, receivedAt) } throws: { ($0 as? any DatabaseError)?.isConstraintFailure == true }
            }
            try await insert("mine.event_id", "mine.received_at")
        }
    }

    @Test
    func captureSelectsEventsOnceAndRereadsEachPage() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            var events: [ValidatedExchangeEvent] = []
            // More events than one fetch batch of 64, so SQLite continues from a keyset boundary.
            for index in 0..<70 {
                events.append(try await StudyDataFixture.accept(
                    fixture, on: app, sequence: UInt64(100 + index), recordID: "capture-\(index)", studies: [0]
                ))
            }
            try await StudyDataFixture.retract(events[10], fixture: fixture, on: app, sequence: 400)
            let study = fixture.studyIDs[0], scope = try ExportScope(nil)
            let postgres = app.db is any PostgresDatabase, retracted = events[20], reversed = events[10]
            var expected = try await Self.reference(studyID: study, versions: .current, on: app.db, scope: scope)
            #expect(expected.count == 69)
            let captured = try await app.db.transaction { database in
                let sql = try #require(database as? any SQLDatabase)
                let query = StudyDataQuery(database: database)
                var candidates = try await StudyDataQuery.CaptureEvents(studyID: study, versions: .current, scope: scope, on: sql)
                var captured: [UUID] = [], pages = 0
                while case let page = try await candidates.next(), !page.isEmpty {
                    #expect((1...16).contains(page.count))
                    captured += try await query.captureOutputs(events: page, studyID: study, versions: .current, scope: scope).map(\.nodeID)
                    pages += 1
                    if pages == 1, postgres {
                        // Commit outside the capture: the retraction applies to later pages, the reversal adds nothing.
                        try await StudyDataFixture.retract(retracted, fixture: fixture, on: app, sequence: 401)
                        try await Self.reverseRetraction(of: reversed, on: app)
                    }
                }
                try await candidates.close()
                #expect(pages == 5)
                return captured
            }
            if postgres {
                let removed = try await Self.nodes(of: retracted, on: app.db)
                expected.removeAll { removed.contains($0) }
            }
            #expect(captured == expected)
        }
    }
}


extension StudyDataWalkTests {
    /// The complete selection, computed over the study's whole eligible set.
    static func reference(
        studyID: UUID, versions: StudyDataQuery.Versions, on database: any Database, scope: ExportScope? = nil
    ) async throws -> [UUID] {
        let sql = try #require(database as? any SQLDatabase)
        let predicate = try scope?.outputPredicate(on: sql) ?? "TRUE"
        let eligible = StudyDataQuery.eligibleOutputs(studyID: studyID, versions: versions, on: sql, matching: predicate)
        return try await StudyDataQuery.outputs(eligible, on: sql).map(\.nodeID)
    }

    static func walk(_ query: StudyDataQuery, studyID: UUID, versions: StudyDataQuery.Versions, limit: Int) async throws -> [UUID] {
        var result: [UUID] = [], before: UUID?
        repeat {
            let page = try await query.page(studyID: studyID, versions: versions, before: before, limit: limit)
            #expect(Set(page.outputs.map(\.eventID)).count <= limit && page.outputs.count <= StudyDataQuery.maximumPageOutputs)
            #expect(before == nil || !page.outputs.isEmpty)
            result += page.outputs.map(\.nodeID)
            before = page.nextBefore
        } while before != nil
        return result
    }

    private static func reverseRetraction(of event: ValidatedExchangeEvent, on app: Application) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let rows = try await sql.raw("""
            SELECT t.event_id FROM clinical_record_retractions t JOIN clinical_point_facts f ON f.record_id = t.record_id
            JOIN clinical_events e ON e.id = f.event_id
            WHERE e.identifier_system = \(bind: event.eventIdentifierSystem) AND e.identifier_value = \(bind: event.eventIdentifierValue)
            """)
            .all()
        let row = try #require(rows.first)
        let retraction = try row.decode(column: "event_id", as: UUID.self)
        #expect(try await ClinicalEventStore(database: app.db).reverseRetraction(eventID: retraction, auditContext: .retractionReversal()))
    }

    private static func nodes(of event: ValidatedExchangeEvent, on database: any Database) async throws -> Set<UUID> {
        let sql = try #require(database as? any SQLDatabase)
        let rows = try await sql.raw("""
            SELECT n.id FROM clinical_event_nodes n JOIN clinical_events e ON e.id = n.event_id
            WHERE e.identifier_system = \(bind: event.eventIdentifierSystem) AND e.identifier_value = \(bind: event.eventIdentifierValue)
            """)
            .all()
        return try Set(rows.map { try $0.decode(column: "id", as: UUID.self) })
    }

    private static func grantedNode(of event: ValidatedExchangeEvent, on database: any Database) async throws -> UUID {
        let nodes = try await nodes(of: event, on: database)
        let sql = try #require(database as? any SQLDatabase)
        let rows = try await sql.raw("SELECT node_id FROM study_data_grants WHERE node_id IN (\(binds: Array(nodes)))").all()
        return try #require(rows.first).decode(column: "node_id", as: UUID.self)
    }
}
