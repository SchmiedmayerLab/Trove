// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


struct StudyExportCaptureSchemaTests {
    @Test
    func exactRangesSealAndRejectWrites() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let study = try await Self.createStudy(on: app.db)
            let job = UUID()
            let request = UUID()
            try await app.db.transaction { database in
                let transaction = try #require(database as? any SQLDatabase)
                try await Self.insertBuild(job, on: transaction)
                try await Self.insertMember(job, kind: "event", ordinal: 2, on: transaction)
                try await Self.insertMember(job, kind: "event", ordinal: 1, on: transaction)
                try await Self.insertMember(job, kind: "task", ordinal: 1, on: transaction)
                try await Self.seal(job, study: study, request: request, counts: (2, 1), on: transaction)
            }
            await #expect(throws: (any Error).self) {
                try await Self.insertMember(job, kind: "task", ordinal: 2, on: sql)
            }
            try await Self.expectImmutable(job: job, study: study, request: request, on: sql)
            let replay = try await sql.raw("""
                SELECT id, event_count, task_count, membership FROM study_export_jobs WHERE study_id = \(bind: study) AND request_id = \(bind: request)
                """)
                .all()
            let root = try #require(replay.first)
            #expect(replay.count == 1)
            #expect(try root.decode(column: "id", as: UUID.self) == job)
            #expect(try root.decode(column: "event_count", as: Int64.self) == 2)
            #expect(try root.decode(column: "task_count", as: Int64.self) == 1)
            #expect(try root.decode(column: "membership", as: Data.self) == Data([0x31]))
            let members = try await sql.raw("""
                SELECT kind, ordinal FROM study_export_capture_members WHERE job_id = \(bind: job) ORDER BY kind, ordinal
                """)
                .all()
            #expect(try members.map { try $0.decode(column: "kind", as: String.self) } == ["event", "event", "task"])
            #expect(try members.map { try $0.decode(column: "ordinal", as: Int64.self) } == [1, 2, 1])
        }
    }

    @Test(arguments: [
        (kind: "event", ordinals: [Int64(1), 3], count: Int64(2)),
        (kind: "task", ordinals: [Int64(1)], count: Int64(2)),
        (kind: "task", ordinals: [Int64(1), 2], count: Int64(1)),
        (kind: "event", ordinals: [Int64](), count: Int64(-1)),
        (kind: "event", ordinals: [Int64(0)], count: Int64(1)),
        (kind: "invalid", ordinals: [Int64(1)], count: Int64(0))
    ])
    func invalidMembersOrCountsRollBack(kind: String, ordinals: [Int64], count: Int64) async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let study = try await Self.createStudy(on: app.db)
            let job = UUID()
            await #expect(throws: (any Error).self) {
                try await app.db.transaction { database in
                    let transaction = try #require(database as? any SQLDatabase)
                    try await Self.insertBuild(job, on: transaction)
                    for ordinal in ordinals {
                        try await Self.insertMember(job, kind: kind, ordinal: ordinal, on: transaction)
                    }
                    try await Self.seal(
                        job,
                        study: study,
                        request: UUID(),
                        counts: (kind == "event" ? count : 0, kind == "task" ? count : 0),
                        on: transaction
                    )
                }
            }
            #expect(try await sql.raw("SELECT id FROM study_export_jobs WHERE id = \(bind: job)").all().isEmpty)
            #expect(try await sql.raw("SELECT job_id FROM study_export_capture_builds WHERE job_id = \(bind: job)").all().isEmpty)
            #expect(try await sql.raw("SELECT job_id FROM study_export_capture_members WHERE job_id = \(bind: job)").all().isEmpty)
        }
    }

    @Test
    func incorrectOutputCountCannotSealAManifest() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let study = try await Self.createStudy(on: app.db)
            let job = UUID()
            let request = UUID()
            await #expect {
                try await app.db.transaction { database in
                    let transaction = try #require(database as? any SQLDatabase)
                    try await Self.insertBuild(job, on: transaction)
                    try await Self.insertMember(job, kind: "event", ordinal: 1, on: transaction)
                    try await Self.insertMember(job, kind: "task", ordinal: 1, on: transaction, completed: true)
                    try await Self.seal(job, study: study, request: request, counts: (1, 1), on: transaction, outputCount: 2)
                }
            } throws: { Self.isCaptureCountError($0) }
            #expect(try await sql.raw("SELECT id FROM study_export_jobs WHERE id = \(bind: job)").all().isEmpty)

            try await app.db.transaction { database in
                let transaction = try #require(database as? any SQLDatabase)
                try await Self.insertBuild(job, on: transaction)
                try await Self.insertMember(job, kind: "event", ordinal: 1, on: transaction)
                try await Self.insertMember(job, kind: "task", ordinal: 1, on: transaction, completed: true)
                try await Self.seal(job, study: study, request: request, counts: (1, 1), on: transaction, outputCount: 3)
            }
            #expect(try await sql.raw("SELECT id FROM study_export_jobs WHERE id = \(bind: job)").all().count == 1)
        }
    }

    @Test
    func buildMustStartBeforeMembersAndCommitWithItsJob() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let build = UUID()
            await #expect(throws: (any Error).self) {
                try await Self.insertMember(build, kind: "event", ordinal: 1, on: sql)
            }
            await #expect(throws: (any Error).self) {
                try await app.db.transaction { database in
                    let transaction = try #require(database as? any SQLDatabase)
                    try await Self.insertBuild(build, on: transaction)
                    try await Self.insertMember(build, kind: "event", ordinal: 1, on: transaction)
                }
            }
            #expect(try await sql.raw("SELECT job_id FROM study_export_capture_builds WHERE job_id = \(bind: build)").all().isEmpty)
            #expect(try await sql.raw("SELECT job_id FROM study_export_capture_members WHERE job_id = \(bind: build)").all().isEmpty)
        }
    }

    /// The check that a build commits with its job is deferred, so a build outside a transaction must be refused up front.
    @Test
    func captureOutsideATransactionIsRefused() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let header = try await ExportMembership.Header(
                studyID: Self.createStudy(on: app.db),
                id: UUID(),
                projectionSeed: UUID(),
                capturedAt: Date(),
                versions: .current,
                scope: ExportScope(nil).value
            )
            await #expect(throws: AuditError.transactionRequired) {
                _ = try await StudyExportCaptureStore(sql: sql).begin(header)
            }
            #expect(try await sql.raw("SELECT job_id FROM study_export_capture_builds").all().isEmpty)
        }
    }

    @Test
    func duplicateStudyRequestCannotCommitAnotherCapture() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let study = try await Self.createStudy(on: app.db)
            let request = UUID()
            let winner = UUID()
            let loser = UUID()
            try await Self.seal(winner, study: study, request: request, counts: (0, 0), on: sql)
            await #expect(throws: (any Error).self) {
                try await app.db.transaction { database in
                    let transaction = try #require(database as? any SQLDatabase)
                    try await Self.insertBuild(loser, on: transaction)
                    try await Self.insertMember(loser, kind: "task", ordinal: 1, on: transaction)
                    let rows = try await transaction.raw("""
                        INSERT INTO study_export_jobs (id, study_id, request_id, membership, task_count, output_count)
                        VALUES (\(bind: loser), \(bind: study), \(bind: request), \(bind: Data([0x32])), 1, 1)
                        ON CONFLICT (study_id, request_id) DO NOTHING RETURNING id
                        """)
                        .all()
                    #expect(rows.isEmpty)
                }
            }
            let roots = try await sql.raw("""
                SELECT id FROM study_export_jobs WHERE study_id = \(bind: study) AND request_id = \(bind: request)
                """)
                .all()
            #expect(try roots.map { try $0.decode(column: "id", as: UUID.self) } == [winner])
            #expect(try await sql.raw("SELECT job_id FROM study_export_capture_builds WHERE job_id = \(bind: loser)").all().isEmpty)
            #expect(try await sql.raw("SELECT job_id FROM study_export_capture_members WHERE job_id = \(bind: loser)").all().isEmpty)
        }
    }

    @Test
    func syntheticRootDefaultsToZeroAndCannotAcquireABuildLater() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let study = try await Self.createStudy(on: app.db)
            let job = UUID()
            try await sql.raw("""
                INSERT INTO study_export_jobs (id, study_id, request_id, membership)
                VALUES (\(bind: job), \(bind: study), \(bind: UUID()), \(bind: Data([0x31])))
                """)
                .run()
            let root = try #require(try await sql.raw("SELECT event_count, task_count FROM study_export_jobs WHERE id = \(bind: job)").first())
            #expect(try root.decode(column: "event_count", as: Int64.self) == 0)
            #expect(try root.decode(column: "task_count", as: Int64.self) == 0)
            await #expect(throws: (any Error).self) { try await Self.insertBuild(job, on: sql) }
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil), arguments: [false, true])
    func sealRejectsAnAdmissionHiddenByAnOlderSnapshot(expandsReceipt: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let study = fixture.studyIDs[1]
            let store = StudyExportCaptureStore(sql: sql)
            let retained = CollectionOmissionTests.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            if expandsReceipt {
                let initial = try await CollectionOmissionTests.submit([retained], fixture: fixture, on: app)
                try #require(initial.first?.receipt != nil)
            }
            var newAdmission = retained
            newAdmission.consentIds = [fixture.consentIDs[1].uuidString.lowercased()]
            let submission = newAdmission
            let job = UUID()
            let request = UUID()
            await #expect {
                try await app.db.transaction { database in
                    let transaction = try #require(database as? any SQLDatabase)
                    try await transaction.raw("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ").run()
                    let snapshot = StudyExportCaptureStore(sql: transaction)
                    let oldWatermark = try await snapshot.omissionWatermark(studyID: study)
                    try #require(oldWatermark == 0)
                    let accepted = try await CollectionOmissionTests.submit([submission], fixture: fixture, on: app)
                    try #require(accepted.first?.receipt != nil)
                    try #require(try await store.omissionWatermark(studyID: study) == 1)
                    try #require(try await snapshot.omissionWatermark(studyID: study) == oldWatermark)
                    try await Self.seal(job, study: study, request: request, counts: (0, 0), on: transaction, watermark: oldWatermark)
                }
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "40001" }
            #expect(try await sql.raw("SELECT id FROM study_export_jobs WHERE id = \(bind: job)").all().isEmpty)
            try await Self.seal(job, study: study, request: request, counts: (0, 0), on: sql, watermark: 1)
            #expect(try await sql.raw("SELECT id FROM study_export_jobs WHERE id = \(bind: job)").all().count == 1)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil))
    func legacySealCannotCompleteABuildFromAnOlderSnapshot() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let study = try await Self.createStudy(on: app.db)
            let job = UUID()
            await #expect {
                try await app.db.transaction { database in
                    let transaction = try #require(database as? any SQLDatabase)
                    try await transaction.raw("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ").run()
                    #expect(try await transaction.raw("SELECT id FROM study_export_jobs WHERE id = \(bind: job)").all().isEmpty)
                    try await Self.seal(job, study: study, request: UUID(), counts: (0, 0), on: sql)
                    try await Self.insertBuild(job, on: transaction)
                }
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "23503" }
            #expect(try await sql.raw("SELECT id FROM study_export_jobs WHERE id = \(bind: job)").all().count == 1)
            #expect(try await sql.raw("SELECT job_id FROM study_export_capture_builds WHERE job_id = \(bind: job)").all().isEmpty)
        }
    }
}

extension StudyExportCaptureSchemaTests {
    struct GrantLayout: Sendable {
        let counts: [String?]
        let sizes: [Int]
        let seals: Bool
        var firstPage: String?
        var pageOwners: [Int] = []
        var json5 = false
    }

    private static func isCaptureCountError(_ error: any Error) -> Bool {
        let message = "Study export capture members must match the job counts"
        return (error as? PSQLError)?.serverInfo?[.message] == message || String(describing: error).contains(message)
    }

    private static func expectImmutable(job: UUID, study: UUID, request: UUID, on sql: any SQLDatabase) async throws {
        var forbidden: [SQLQueryString] = [
            "UPDATE study_export_jobs SET task_count = 0 WHERE id = \(bind: job)",
            "DELETE FROM study_export_jobs WHERE id = \(bind: job)",
            "UPDATE study_export_capture_builds SET job_id = \(bind: UUID()) WHERE job_id = \(bind: job)",
            "DELETE FROM study_export_capture_builds WHERE job_id = \(bind: job)",
            "UPDATE study_export_capture_members SET ordinal = 3 WHERE job_id = \(bind: job)",
            "DELETE FROM study_export_capture_members WHERE job_id = \(bind: job)"
        ]
        if sql.dialect.name == "sqlite" {
            forbidden += [
                "INSERT OR REPLACE INTO study_export_capture_builds (job_id) VALUES (\(bind: job))",
                """
                INSERT OR REPLACE INTO study_export_capture_members (job_id, kind, ordinal, participant_id, enrollment_id, member)
                VALUES (\(bind: job), 'event', 1, \(bind: UUID()), \(bind: UUID()), X'00')
                """,
                """
                INSERT OR REPLACE INTO study_export_jobs (id, study_id, request_id, membership)
                VALUES (\(bind: UUID()), \(bind: study), \(bind: request), X'00')
                """
            ]
        } else {
            forbidden.append("""
                INSERT INTO study_export_jobs (id, study_id, request_id, membership)
                VALUES (\(bind: UUID()), \(bind: study), \(bind: request), \(bind: Data([0x00])))
                ON CONFLICT (study_id, request_id) DO UPDATE SET membership = EXCLUDED.membership
                """)
        }
        for statement in forbidden {
            await #expect(throws: (any Error).self) { try await sql.raw(statement).run() }
        }
    }

    private static func createStudy(on database: any Database) async throws -> UUID {
        let group = try await GroupFixtures.createGroup(on: database, name: "Capture \(UUID())")
        let study = try await StudyFixtures.createStudy(on: database, groupId: group.requireId())
        return try study.requireId()
    }

    private static func insertBuild(_ job: UUID, on sql: any SQLDatabase) async throws {
        try await sql.raw("INSERT INTO study_export_capture_builds (job_id) VALUES (\(bind: job))").run()
    }

    private static func insertMember(
        _ job: UUID, kind: String, ordinal: Int64, on sql: any SQLDatabase, completed: Bool = false
    ) async throws {
        let revision: Int? = kind == "task" ? 1 : nil
        let value = kind == "task" ? (completed ? #"{"task":{"completion":{}}}"# : #"{"task":{}}"#) : #"{"outputs":[{}]}"#
        try await sql.raw("""
            INSERT INTO study_export_capture_members (job_id, kind, ordinal, participant_id, enrollment_id, member, task_revision)
            VALUES (\(bind: job), \(bind: kind), \(bind: ordinal), \(bind: UUID()), \(bind: UUID()), \(bind: Data(value.utf8)), \(bind: revision))
            """)
            .run()
    }

    private static func seal(
        _ job: UUID,
        study: UUID,
        request: UUID,
        counts: (events: Int64, tasks: Int64),
        on sql: any SQLDatabase,
        watermark: Int64 = 0,
        outputCount: Int64? = nil,
        grantPages: Int64 = 0
    ) async throws {
        try await sql.raw("""
            INSERT INTO study_export_jobs
                (id, study_id, request_id, membership, event_count, task_count, omission_watermark, output_count, grant_page_count)
            VALUES (\(bind: job), \(bind: study), \(bind: request), \(bind: Data([0x31])),
                \(bind: counts.events), \(bind: counts.tasks), \(bind: watermark),
                \(bind: outputCount ?? counts.events + counts.tasks), \(bind: grantPages))
            """)
            .run()
    }

    private static func insertGrantLayout(
        _ job: UUID, layout: GrantLayout, on sql: any SQLDatabase
    ) async throws {
        try await insertBuild(job, on: sql)
        let owners = (0..<max(1, layout.counts.count)).map { _ in (participant: UUID(), enrollment: UUID()) }
        let events = layout.counts.map { count in
            let field = count.map { ",\"additionalGrantCount\":\($0)" } ?? ""
            return "{\"outputs\":[{}]\(field)}"
        }
        let pages = layout.sizes.enumerated().map { index, count in
            (index == 0 ? layout.firstPage : nil) ?? ("[" + Array(repeating: "{}", count: count).joined(separator: ",") + "]")
        }
        for (kind, members) in [("grant-page", pages), ("event", events)] {
            for (index, member) in members.enumerated().reversed() {
                let ownerIndex = layout.pageOwners.isEmpty ? 0 : (kind == "event" ? index : layout.pageOwners[index])
                let owner = owners[ownerIndex]
                try await sql.raw("""
                    INSERT INTO study_export_capture_members (job_id, kind, ordinal, participant_id, enrollment_id, member)
                    VALUES (\(bind: job), \(bind: kind), \(bind: Int64(index + 1)), \(bind: owner.participant),
                        \(bind: owner.enrollment), \(bind: Data(member.utf8)))
                    """)
                    .run()
            }
        }
    }

    @Test(arguments: [
        GrantLayout(counts: [nil, "null"], sizes: [], seals: true),
        .init(counts: ["129", nil, "2", "128"], sizes: [128, 1, 2, 128], seals: true, pageOwners: [0, 0, 2, 3]),
        .init(counts: ["1", nil, "1"], sizes: [1, 1], seals: true, pageOwners: [0, 2]),
        .init(counts: ["1", nil, "1"], sizes: [1, 1], seals: false, pageOwners: [2, 0]),
        .init(counts: ["129", "1"], sizes: [128, 1, 1], seals: false, pageOwners: [1, 0, 1]),
        .init(counts: [nil], sizes: [1], seals: false),
        .init(counts: ["0"], sizes: [1], seals: false),
        .init(counts: ["1"], sizes: [], seals: false),
        .init(counts: ["129", nil, "2", "128"], sizes: [128, 2, 1, 128], seals: false),
        .init(counts: [#""1""#], sizes: [1], seals: false),
        .init(counts: ["1.0"], sizes: [1], seals: false),
        .init(counts: ["9223372036854775808"], sizes: [], seals: false),
        .init(counts: [#"1,"\u0061dditionalGrantCount":1"#], sizes: [1], seals: false),
        .init(counts: ["+1"], sizes: [1], seals: false, json5: true),
        .init(counts: ["0x1"], sizes: [1], seals: false, json5: true),
        .init(counts: ["1"], sizes: [1], seals: false, firstPage: "[+1]", json5: true),
        .init(counts: ["1"], sizes: [1], seals: false, firstPage: "[0x1]", json5: true)
    ])
    func grantPagesMustMatchEventDeclarations(layout: GrantLayout) async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let study = try await Self.createStudy(on: app.db)
            let job = UUID()
            let attempt: @Sendable () async throws -> Void = {
                try await app.db.transaction { database in
                    let transaction = try #require(database as? any SQLDatabase)
                    try await Self.insertGrantLayout(job, layout: layout, on: transaction)
                    try await Self.seal(
                        job,
                        study: study,
                        request: UUID(),
                        counts: (Int64(layout.counts.count), 0),
                        on: transaction,
                        grantPages: Int64(layout.sizes.count)
                    )
                }
            }
            if layout.seals {
                try await attempt()
            } else {
                await #expect { try await attempt() } throws: { error in
                    Self.isCaptureCountError(error) || (layout.json5 && (error as? PSQLError)?.serverInfo?[.sqlState] == "22P02")
                }
                #expect(try await sql.raw("SELECT job_id FROM study_export_capture_builds WHERE job_id = \(bind: job)").all().isEmpty)
                #expect(try await sql.raw("SELECT job_id FROM study_export_capture_members WHERE job_id = \(bind: job)").all().isEmpty)
            }
            #expect(try await sql.raw("SELECT id FROM study_export_jobs WHERE id = \(bind: job)").all().count == (layout.seals ? 1 : 0))
        }
    }

    @Test(arguments: [
        (kind: "task", member: #"{"task":false}"#, claimed: Int64(1)),
        (kind: "task", member: #"{"task":{"completion":[]}}"#, claimed: Int64(2)),
        (kind: "event", member: #"{"outputs":[{}],"\u006futputs":[{},{}]}"#, claimed: Int64(1)),
        (kind: "event", member: #"{"outputs":[{}],"\u006futputs":[{},{}]}"#, claimed: Int64(2)),
        (kind: "task", member: #"{"task":{"completion":null},"task":{"completion":{}}}"#, claimed: Int64(1)),
        (kind: "task", member: #"{"task":{"completion":null},"task":{"completion":{}}}"#, claimed: Int64(2)),
        (kind: "task", member: #"{"task":{"completion":null,"c\u006fmpletion":{}}}"#, claimed: Int64(1)),
        (kind: "task", member: #"{"task":{"completion":null,"c\u006fmpletion":{}}}"#, claimed: Int64(2))
    ])
    func malformedMemberCannotSealAnOutputCount(kind: String, member: String, claimed: Int64) async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let study = try await Self.createStudy(on: app.db)
            let job = UUID()
            await #expect {
                try await app.db.transaction { database in
                    let transaction = try #require(database as? any SQLDatabase)
                    try await Self.insertBuild(job, on: transaction)
                    let revision: Int? = kind == "task" ? 1 : nil
                    try await transaction.raw("""
                        INSERT INTO study_export_capture_members (job_id, kind, ordinal, participant_id, enrollment_id, member, task_revision)
                        VALUES (\(bind: job), \(bind: kind), 1, \(bind: UUID()), \(bind: UUID()), \(bind: Data(member.utf8)), \(bind: revision))
                        """)
                        .run()
                    let counts: (events: Int64, tasks: Int64) = kind == "task" ? (0, 1) : (1, 0)
                    try await Self.seal(job, study: study, request: UUID(), counts: counts, on: transaction, outputCount: claimed)
                }
            } throws: { Self.isCaptureCountError($0) }
            #expect(try await sql.raw("SELECT id FROM study_export_jobs WHERE id = \(bind: job)").all().isEmpty)
        }
    }
}
