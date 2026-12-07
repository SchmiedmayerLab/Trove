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


extension StudyDataWalkTests {
    @Test
    func outputsGrantedSeveralTimesInOneStudyAreSelectedOnce() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let consent = try await Self.grantTwice(fixture: fixture, events: 5, on: app)
            let study = fixture.studyIDs[0], query = StudyDataQuery(database: app.db)
            #expect(try await Self.grantCount(studyID: study, on: app.db) == 10)
            #expect(try await Self.grantCount(studyID: study, on: app.db, consentID: consent) == 5)
            let expected = try await Self.reference(studyID: study, versions: .current, on: app.db)
            #expect(expected.count == 5 && Set(expected).count == 5)
            for limit in [1, 2, 3, 100] {
                #expect(try await Self.walk(query, studyID: study, versions: .current, limit: limit) == expected)
            }
            #expect(try await Self.capture(studyID: study, on: app).flatMap { $0.map(\.nodeID) } == expected)
        }
    }

    @Test
    func tiedReceiptTimesPageInEventOrder() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let accept = { (index: Int) in
                _ = try await StudyDataFixture.accept(fixture, on: app, sequence: UInt64(100 + index), recordID: "tie-\(index)", studies: [0])
            }
            // Events 1 to 10 share one receipt time between event 0 and the 60 later events. In page order SQLite's
            // first capture batch of 64 ends inside the tie.
            for index in 0..<2 { try await accept(index) }
            try await Self.receiving(secondsAfterLatest: 0, on: app) {
                for index in 2..<11 { try await accept(index) }
            }
            for index in 11..<71 { try await accept(index) }
            let sql = try #require(app.db as? any SQLDatabase)
            let ties = try await sql.raw("SELECT COUNT(*) AS count FROM clinical_events GROUP BY received_at HAVING COUNT(*) > 1").all()
            #expect(try ties.map { try $0.decode(column: "count", as: Int.self) } == [10])
            let study = fixture.studyIDs[0], query = StudyDataQuery(database: app.db)
            let expected = try await Self.reference(studyID: study, versions: .current, on: app.db)
            #expect(expected.count == 71 && Set(expected).count == 71)
            for limit in [1, 2, 3] {
                #expect(try await Self.walk(query, studyID: study, versions: .current, limit: limit) == expected)
            }
            #expect(try await Self.capture(studyID: study, on: app).flatMap { $0.map(\.nodeID) } == expected)
        }
    }

    @Test
    func pagesSplitBeforeExceedingTheOutputBound() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            // Oldest first. In page order the first page stops before the third event (1,025 outputs) and the second one
            // fits exactly 1,024.
            for (index, count) in [224, 400, 400, 225, 400].enumerated() {
                let event = try ClinicalRecordStoreTests.event(
                    source: fixture.source,
                    sequence: 100 + index,
                    version: "1",
                    record: "bound-\(index)",
                    outputs: (0..<count).map { "\(index)-\($0)" }
                )
                try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    _ = try await ClinicalEventStore(database: app.db).accept(
                        event, sourceID: fixture.source.id, targets: fixture.targets(for: event, studies: [0]), installation: fixture.installation
                    )
                }
            }
            let study = fixture.studyIDs[0], query = StudyDataQuery(database: app.db)
            let expected = try await Self.reference(studyID: study, versions: .current, on: app.db)
            #expect(expected.count == 1_649)
            let pages = try await Self.capture(studyID: study, on: app)
            #expect(pages.map(\.count) == [625, 1_024] && pages.map { Set($0.map(\.eventID)).count } == [2, 3])
            #expect(pages.flatMap { $0.map(\.nodeID) } == expected)
            let first = try await query.page(studyID: study, limit: 100)
            #expect(first.outputs.count == 625 && first.nextBefore != nil)
            #expect(try await Self.walk(query, studyID: study, versions: .current, limit: 100) == expected)
        }
    }
}


extension StudyDataWalkTests {
    /// The pages of a complete capture of the study's current outputs.
    static func capture(studyID: UUID, on app: Application) async throws -> [[StudyDataQuery.Output]] {
        let scope = try ExportScope(nil)
        return try await app.db.transaction { database in
            let sql = try #require(database as? any SQLDatabase)
            let query = StudyDataQuery(database: database)
            var candidates = try await StudyDataQuery.CaptureEvents(studyID: studyID, versions: .current, scope: scope, on: sql)
            var pages: [[StudyDataQuery.Output]] = []
            while case let page = try await candidates.next(), !page.isEmpty {
                #expect(page.count <= 16)
                pages.append(try await query.captureOutputs(events: page, studyID: studyID, versions: .current, scope: scope))
            }
            try await candidates.close()
            return pages
        }
    }

    /// Accepts events into the first study, then grants each of them again in that study under an adopted look-back revision.
    /// Returns the adopted consent.
    static func grantTwice(fixture: ClinicalEventStoreTests.Fixture, events: Int, on app: Application) async throws -> UUID {
        let store = ClinicalEventStore(database: app.db)
        var receipts: [ClinicalEventReceipt] = []
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            for index in 0..<events {
                let event = try ClinicalEventStoreTests.event(source: fixture.source, sequence: 100 + index)
                receipts.append(
                    try await store.accept(event, sourceID: fixture.source.id, targets: [fixture.targets[0]], installation: fixture.installation)
                )
            }
        }
        let consent = try await StudyDataQueryTests.adoptLookBackRevision(fixture: fixture, on: app)
        try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
            for receipt in receipts {
                _ = try await ClinicalAttributionStore(database: app.db).attribute(
                    eventID: receipt.eventID,
                    sourceID: fixture.source.id,
                    commandID: UUID(),
                    targets: [.init(consentID: consent, outputFullURLs: ["urn:uuid:point"])],
                    installation: fixture.installation
                )
            }
        }
        return consent
    }

    static func grantCount(studyID: UUID, on database: any Database, consentID: UUID? = nil) async throws -> Int {
        let sql = try #require(database as? any SQLDatabase)
        let consent: SQLQueryString = consentID.map { "AND consent_id = \(bind: $0)" } ?? ""
        let rows = try await sql.raw("SELECT COUNT(*) AS count FROM study_data_grants WHERE study_id = \(bind: studyID) \(consent)").all()
        return try #require(rows.first).decode(column: "count", as: Int.self)
    }

    /// Runs `body` with every inserted event received `seconds` after the latest earlier event instead of at the current time.
    static func receiving<T>(secondsAfterLatest seconds: Int, on app: Application, _ body: () async throws -> T) async throws -> T {
        let sql = try #require(app.db as? any SQLDatabase)
        let postgres = app.db is any PostgresDatabase
        if postgres {
            try await sql.raw("""
                CREATE FUNCTION test_receipt_time() RETURNS trigger AS $$
                BEGIN NEW.received_at := (SELECT max(received_at) FROM clinical_events) + \(literal: seconds) * interval '1 second'; RETURN NEW; END;
                $$ LANGUAGE plpgsql
                """)
                .run()
            try await sql.raw("CREATE TRIGGER test_receipt_time BEFORE INSERT ON clinical_events FOR EACH ROW EXECUTE FUNCTION test_receipt_time()")
                .run()
        } else {
            // SQLite cannot assign to NEW, so the trigger updates the inserted row while the append-only guard is lifted.
            try await sql.raw("DROP TRIGGER clinical_events_no_update").run()
            try await sql.raw("""
                CREATE TRIGGER test_receipt_time AFTER INSERT ON clinical_events BEGIN
                UPDATE clinical_events SET received_at = \(literal: seconds)
                    + (SELECT received_at FROM clinical_events WHERE id <> NEW.id ORDER BY received_at DESC LIMIT 1)
                WHERE id = NEW.id; END
                """)
                .run()
        }
        let result = try await body()
        // Each test owns its database, so a failure in `body` that skips this restore cannot affect other tests.
        if postgres {
            try await sql.raw("DROP TRIGGER test_receipt_time ON clinical_events").run()
            try await sql.raw("DROP FUNCTION test_receipt_time()").run()
        } else {
            try await sql.raw("DROP TRIGGER test_receipt_time").run()
            try await sql.raw("""
                CREATE TRIGGER clinical_events_no_update BEFORE UPDATE ON clinical_events
                BEGIN SELECT RAISE(ABORT, 'Clinical event and grant history is append-only'); END
                """)
                .run()
        }
        return result
    }
}
