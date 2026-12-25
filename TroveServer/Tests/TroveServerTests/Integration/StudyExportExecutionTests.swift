// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


struct StudyExportExecutionTests {
    @Test
    func expiredLeaseCanBeReplacedButCannotPublish() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let job = try await Self.createJob(on: app.db, sql: sql)
            let execution = StudyExportExecution(sql: sql)
            let original = try #require(try await execution.claim(job))
            #expect(try await execution.claim(job) == nil)

            try await Self.expectExpired(original, on: app.db, sql: sql)

            #expect(try await execution.claim(job) == nil)
            #expect(try await execution.expire(job))
            let replacement = try #require(try await execution.claim(job))
            #expect(replacement.attemptID != original.attemptID)
            #expect(try await execution.renew(original) == false)
            try await execution.release(original)
            #expect(try await execution.claim(job) == nil)
            #expect(try await Self.insertFile(job, attempt: original.attemptID, on: sql) == nil)
            try await Self.sealEmpty(replacement, on: app.db)

            #expect(try await execution.renew(replacement) == false)
            try await execution.release(replacement)
            #expect(try await execution.claim(job) == nil)
            let file = try #require(try await sql.raw("SELECT attempt_id FROM study_export_files WHERE id = \(bind: job)").first())
            #expect(try file.decode(column: "attempt_id", as: UUID.self) == replacement.attemptID)
        }
    }

    @Test
    func releasingCurrentAttemptAllowsImmediateRetry() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let job = try await Self.createJob(on: app.db, sql: sql)
            let execution = StudyExportExecution(sql: sql)
            #expect(try await Self.insertFile(job, attempt: UUID(), on: sql) == nil)
            let failed = try #require(try await execution.claim(job))
            try await execution.release(failed)
            #expect(try await Self.insertFile(job, attempt: failed.attemptID, on: sql) == nil)
            let retry = try #require(try await execution.claim(job))
            #expect(retry.attemptID != failed.attemptID)
        }
    }

    @Test
    func currentLeaseRenewsFromTheDatabaseClock() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let job = try await Self.createJob(on: app.db, sql: sql)
            let execution = StudyExportExecution(sql: sql)
            let lease = try #require(try await execution.claim(job))
            let earlyDeadline: SQLQueryString = sql.dialect.name == "sqlite"
                ? "\(StudyExportExecution.sqliteClock) + 60.0 / 86400.0"
                : "\(StudyExportExecution.postgresClock) + interval '1 minute'"
            try await sql.raw("""
                UPDATE study_export_executions SET lease_expires_at = \(earlyDeadline) WHERE id = \(bind: job)
                """)
                .run()
            #expect(try await app.grove[StudyService.self].exportLeaseHeartbeat.renew(lease))
            let extended = try await sql.raw("""
                SELECT id FROM study_export_executions
                WHERE id = \(bind: job) AND attempt_id = \(bind: lease.attemptID) AND lease_expires_at > \(earlyDeadline)
                """)
                .first()
            #expect(extended != nil)
            #expect(try await execution.claim(job) == nil)
        }
    }

    @Test
    func cleanupRetiresExpiredAttemptsAndPreservesReadyAndActiveObjects() async throws {
        try await TestApp.withApp { app, _ in
            try await Self.exerciseCleanup(on: app.db)
        }
    }

    @Test
    func stagedMembersCannotCommitWithoutAReadyFile() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let job = try await Self.createJob(on: app.db, sql: sql)
            let lease = try #require(try await StudyExportExecution(sql: sql).claim(job))
            for attempt in [nil, UUID()] as [UUID?] {
                await #expect(throws: (any Error).self) {
                    try await app.db.transaction { database in
                        let transaction = try #require(database as? any SQLDatabase)
                        try await Self.insertBuild(lease, on: transaction)
                        try await Self.insertMember(job, ordinal: 1, on: transaction)
                        #expect(try await Self.memberOrdinals(job, on: transaction) == [1])
                        if let attempt {
                            #expect(try await Self.insertFile(job, attempt: attempt, on: transaction, recordCount: 1) == nil)
                        }
                    }
                }
                #expect(try await Self.memberOrdinals(job, on: sql).isEmpty)
            }
            try await Self.sealEmpty(lease, on: app.db)
        }
    }

    @Test
    func indexBuildRequiresTheSameReadyAttemptEvenWithoutMembers() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let job = try await Self.createJob(on: app.db, sql: sql)
            let current = try #require(try await StudyExportExecution(sql: sql).claim(job))
            let stale = StudyExportExecution.Lease(jobID: job, attemptID: UUID())
            await #expect(throws: (any Error).self) { try await Self.insertMember(job, ordinal: 1, on: sql) }
            await #expect(throws: (any Error).self) {
                try await app.db.transaction { database in
                    let transaction = try #require(database as? any SQLDatabase)
                    try await Self.insertBuild(current, on: transaction)
                }
            }
            await #expect(throws: (any Error).self) {
                _ = try await Self.insertFile(job, attempt: current.attemptID, on: sql)
            }
            await #expect(throws: (any Error).self) {
                try await app.db.transaction { database in
                    let transaction = try #require(database as? any SQLDatabase)
                    try await Self.insertBuild(stale, on: transaction)
                    _ = try await Self.insertFile(job, attempt: current.attemptID, on: transaction)
                }
            }
            #expect(try await sql.raw("SELECT job_id FROM study_export_index_builds WHERE job_id = \(bind: job)").all().isEmpty)
            try await Self.sealEmpty(current, on: app.db)
        }
    }

    @Test(arguments: [
        (ordinals: [Int64(1), 3], recordCount: Int64(2)),
        (ordinals: [Int64(1)], recordCount: Int64(2)),
        (ordinals: [Int64(1), 2], recordCount: Int64(1)),
        (ordinals: [Int64](), recordCount: Int64(-1))
    ])
    func readyFileRequiresExactMemberRange(ordinals: [Int64], recordCount: Int64) async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let job = try await Self.createJob(on: app.db, sql: sql)
            let lease = try #require(try await StudyExportExecution(sql: sql).claim(job))
            await #expect(throws: (any Error).self) {
                try await app.db.transaction { database in
                    let transaction = try #require(database as? any SQLDatabase)
                    try await Self.insertBuild(lease, on: transaction)
                    for ordinal in ordinals {
                        try await Self.insertMember(job, ordinal: ordinal, on: transaction)
                    }
                    _ = try await StudyExportExecution(sql: transaction).sealIndex(lease)
                    _ = try await Self.insertFile(job, attempt: lease.attemptID, on: transaction, recordCount: recordCount)
                }
            }
            #expect(try await Self.memberOrdinals(job, on: sql).isEmpty)
            try await Self.sealEmpty(lease, on: app.db)
        }
    }

    @Test
    func sealedMemberRangeCannotGrow() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let job = try await Self.createJob(on: app.db, sql: sql)
            let lease = try #require(try await StudyExportExecution(sql: sql).claim(job))
            try await app.db.transaction { database in
                let transaction = try #require(database as? any SQLDatabase)
                try await Self.insertBuild(lease, on: transaction)
                try await Self.insertMember(job, ordinal: 2, on: transaction)
                try await Self.insertMember(job, ordinal: 1, on: transaction)
                #expect(try await StudyExportExecution(sql: transaction).sealIndex(lease) == 2)
                let file = try #require(try await Self.insertFile(job, attempt: lease.attemptID, on: transaction, recordCount: 2))
                #expect(try file.decode(column: "record_count", as: Int64.self) == 2)
            }
            await #expect(throws: (any Error).self) { try await Self.insertMember(job, ordinal: 3, on: sql) }
            #expect(try await Self.memberOrdinals(job, on: sql) == [1, 2])
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") == nil, "Requires an isolated SQLite test database"))
    func sqliteFrozenTablesHaveNoAlternateRowIdentity() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let tables = try await sql.raw("""
                SELECT name, wr FROM pragma_table_list
                WHERE name IN (
                    'study_export_jobs', 'study_export_executions', 'study_export_files', 'study_export_attempts',
                    'study_export_file_members', 'study_export_index_builds'
                )
                """)
                .all()
            #expect(tables.count == 6)
            for table in tables {
                #expect(try table.decode(column: "wr", as: Int.self) == 1)
            }
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") == nil, "Requires an isolated SQLite test database"))
    func sqliteCannotRewriteStagedOrSealedMembers() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let job = try await Self.createJob(on: app.db, sql: sql)
            let lease = try #require(try await StudyExportExecution(sql: sql).claim(job))
            try await app.db.transaction { database in
                let transaction = try #require(database as? any SQLDatabase)
                try await Self.insertBuild(lease, on: transaction)
                for ordinal: SQLQueryString in ["0", "-1", "1.5"] {
                    await #expect(throws: (any Error).self) {
                        try await transaction.raw("""
                            INSERT INTO study_export_file_members (job_id, ordinal, member)
                            VALUES (\(bind: job), \(ordinal), X'01')
                            """)
                            .run()
                    }
                }
                try await Self.insertMember(job, ordinal: 1, on: transaction)
                try await Self.expectMemberMutationsRejected(job, on: transaction)
                #expect(try await StudyExportExecution(sql: transaction).sealIndex(lease) == 1)
                await #expect(throws: (any Error).self) { try await Self.insertMember(job, ordinal: 2, on: transaction) }
                try #require(try await Self.insertFile(job, attempt: lease.attemptID, on: transaction, recordCount: 1) != nil)
            }
            try await Self.expectMemberMutationsRejected(job, on: sql)
            for statement: SQLQueryString in [
                "UPDATE study_export_index_builds SET attempt_id = \(bind: UUID()) WHERE job_id = \(bind: job)",
                "UPDATE study_export_index_builds SET record_count = 1 WHERE job_id = \(bind: job)",
                "DELETE FROM study_export_index_builds WHERE job_id = \(bind: job)",
                """
                INSERT OR REPLACE INTO study_export_index_builds (job_id, attempt_id) VALUES (\(bind: job), \(bind: UUID()))
                """
            ] {
                await #expect(throws: (any Error).self) { try await sql.raw(statement).run() }
            }
            let row = try #require(try await sql.raw("SELECT member FROM study_export_file_members WHERE job_id = \(bind: job)").first())
            #expect(try row.decode(column: "member", as: Data.self) == Data([0x33]))
        }
    }
}

extension StudyExportExecutionTests {
    private static func expectExpired(_ original: StudyExportExecution.Lease, on database: any Database, sql: any SQLDatabase) async throws {
        if sql.dialect.name == "sqlite" {
            try await sql.raw("""
                UPDATE study_export_executions SET lease_expires_at = \(StudyExportExecution.sqliteClock) - 1.0
                WHERE id = \(bind: original.jobID)
                """)
                .run()
            #expect(try await Self.insertFile(original.jobID, attempt: original.attemptID, on: sql) == nil)
            #expect(try await StudyExportExecution(sql: sql).renew(original) == false)
        } else {
            try await database.transaction { database in
                let transaction = try #require(database as? any SQLDatabase)
                try await transaction.raw("""
                    UPDATE study_export_executions SET lease_expires_at = transaction_timestamp() + interval '1 millisecond'
                    WHERE id = \(bind: original.jobID)
                    """)
                    .run()
                try await transaction.raw("SELECT pg_sleep(0.01)").run()
                #expect(try await Self.insertFile(original.jobID, attempt: original.attemptID, on: transaction) == nil)
                #expect(try await StudyExportExecution(sql: transaction).renew(original) == false)
            }
        }
    }

    private static func exerciseCleanup(on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        let execution = StudyExportExecution(sql: sql)
        let job = try await Self.createJob(on: database, sql: sql)
        let expired = try #require(try await execution.claim(job))
        let expiry: SQLQueryString = sql.dialect.name == "sqlite"
            ? "\(StudyExportExecution.sqliteClock) - 1.0" : "\(StudyExportExecution.postgresClock) - interval '1 hour'"
        try await sql.raw("""
            UPDATE study_export_executions SET lease_expires_at = \(expiry) WHERE id = \(bind: job)
            """)
            .run()
        let readyJob = try await Self.createJob(on: database, sql: sql)
        let abandoned = try #require(try await execution.claim(readyJob))
        try await execution.release(abandoned)
        let ready = try #require(try await execution.claim(readyJob))
        try await Self.sealEmpty(ready, on: database)
        let readyPrefix = StudyExportArchiveStorage.Scope(jobID: readyJob, attemptID: ready.attemptID).prefix
        let expiredPrefix = StudyExportArchiveStorage.Scope(jobID: job, attemptID: expired.attemptID).prefix
        let abandonedPrefix = StudyExportArchiveStorage.Scope(jobID: abandoned.jobID, attemptID: abandoned.attemptID).prefix

        let first = try await StudyExportExecution.cleanup(on: database, limit: 100) { prefix in
            #expect(prefix == expiredPrefix + "/" || prefix == abandonedPrefix + "/")
            if prefix == abandonedPrefix + "/" { throw CancellationError() }
        }
        #expect(first.deleted == 1)
        #expect(first.failed == 1)
        // The cleanup of its objects leaves an expired attempt for the next claim, which counts it as a failure.
        let retained = try #require(try await sql.raw("SELECT attempt_id FROM study_export_executions WHERE id = \(bind: job)").first())
        #expect(try retained.decode(column: "attempt_id", as: UUID?.self) == expired.attemptID)
        #expect(try await execution.renew(expired) == false)
        #expect(try await Self.insertFile(job, attempt: expired.attemptID, on: sql) == nil)

        #expect(try await execution.expire(job))
        let active = try #require(try await execution.claim(job))
        let activePrefix = StudyExportArchiveStorage.Scope(jobID: job, attemptID: active.attemptID).prefix
        let provider = InMemoryObjectStorageProvider()
        // The expired worker's PUT arrives after the first cleanup ran.
        for prefix in [readyPrefix, activePrefix, expiredPrefix, abandonedPrefix] {
            try await provider.upload(data: Data([1]), key: prefix + "/roots", contentType: "application/octet-stream")
        }
        try await sql.raw("""
            UPDATE study_export_attempts SET cleanup_after = \(expiry)
            WHERE attempt_id IN (\(bind: expired.attemptID), \(bind: abandoned.attemptID))
            """)
            .run()
        let second = try await StudyExportExecution.cleanup(on: database, limit: 100) { prefix in
            for key in try await provider.keys(prefix: prefix) { try await provider.delete(key: key) }
        }
        #expect(second.deleted == 2)
        #expect(second.failed == 0)
        let remaining = try await provider.keys(prefix: "study-export-archives/")
        #expect(Set(remaining) == [readyPrefix + "/roots", activePrefix + "/roots"])
    }

    static func createJob(on database: any Database, sql: any SQLDatabase) async throws -> UUID {
        let group = try await GroupFixtures.createGroup(on: database, name: "Export \(UUID())")
        let study = try await StudyFixtures.createStudy(on: database, groupId: group.requireId())
        let job = UUID()
        let studyID = try study.requireId()
        try await database.transaction { database in
            let transaction = try #require(database as? any SQLDatabase)
            // Like the capture itself, because the database refuses to seal one under repeatable reads.
            try await StudyExportExecution.readCommitted(on: transaction)
            try await transaction.raw("INSERT INTO study_export_capture_builds (job_id) VALUES (\(bind: job))").run()
            try await transaction.raw("""
                INSERT INTO study_export_jobs (id, study_id, request_id, membership)
                VALUES (\(bind: job), \(bind: studyID), \(bind: UUID()), \(bind: Data([0x31])))
                """)
                .run()
        }
        try await StudyExportExecution(sql: sql).enqueue(job)
        return job
    }

    static func sealEmpty(_ lease: StudyExportExecution.Lease, on database: any Database) async throws {
        try await database.transaction { database in
            let sql = try #require(database as? any SQLDatabase)
            try await Self.insertBuild(lease, on: sql)
            #expect(try await StudyExportExecution(sql: sql).sealIndex(lease) == 0)
            try #require(try await Self.insertFile(lease.jobID, attempt: lease.attemptID, on: sql) != nil)
        }
    }

    static func insertBuild(_ lease: StudyExportExecution.Lease, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            INSERT INTO study_export_index_builds (job_id, attempt_id) VALUES (\(bind: lease.jobID), \(bind: lease.attemptID))
            """)
            .run()
    }

    static func insertFile(_ job: UUID, attempt: UUID, on sql: any SQLDatabase, recordCount: Int64 = 0) async throws -> (any SQLRow)? {
        try await sql.raw("""
            INSERT INTO study_export_files (id, attempt_id, manifest, record_count, content_descriptor)
            VALUES (\(bind: job), \(bind: attempt), \(bind: Data([0x7b, 0x7d])), \(bind: recordCount), \(bind: Data([0x32])))
            RETURNING id, record_count
            """)
            .first()
    }

    static func insertMember(_ job: UUID, ordinal: Int64, on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            INSERT INTO study_export_file_members (job_id, ordinal, member)
            VALUES (\(bind: job), \(bind: ordinal), \(bind: Data([0x33])))
            """)
            .run()
    }

    static func memberOrdinals(_ job: UUID, on sql: any SQLDatabase) async throws -> [Int64] {
        try await sql.raw("SELECT ordinal FROM study_export_file_members WHERE job_id = \(bind: job) ORDER BY ordinal")
            .all()
            .map { try $0.decode(column: "ordinal", as: Int64.self) }
    }

    private static func expectMemberMutationsRejected(_ job: UUID, on sql: any SQLDatabase) async throws {
        for statement: SQLQueryString in [
            "UPDATE study_export_file_members SET member = X'01' WHERE job_id = \(bind: job)",
            "DELETE FROM study_export_file_members WHERE job_id = \(bind: job)",
            """
            INSERT OR REPLACE INTO study_export_file_members (job_id, ordinal, member) VALUES (\(bind: job), 1, X'01')
            """
        ] {
            await #expect(throws: (any Error).self) { try await sql.raw(statement).run() }
        }
    }
}


extension StudyExportExecutionTests {
    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil))
    func concurrentHeartbeatsRejectReplacedAttemptWhilePrimaryIsBusy() async throws {
        try await TestApp.withApp(postgresConnectionsPerEventLoop: 1) { app, _ in
            let service = app.grove[StudyService.self]
            let repository = service.repository
            let primary = repository.database
            let sql = try #require(primary as? any SQLDatabase)
            let execution = StudyExportExecution(sql: sql)
            let job = try await Self.createJob(on: primary, sql: sql)
            let stale = try #require(try await execution.claim(job))
            try await execution.release(stale)
            let active = try #require(try await execution.claim(job))
            let otherJob = try await Self.createJob(on: primary, sql: sql)
            let other = try #require(try await execution.claim(otherJob))
            let study = try #require(try await sql.raw("SELECT study_id FROM study_export_jobs WHERE id = \(bind: job)").first())
            let studyID = try study.decode(column: "study_id", as: UUID.self)

            try await primary.transaction { transaction in
                try await repository.lockStudy(id: studyID, on: transaction)
                // Competing jobs share the heartbeat pool while the primary slot is occupied.
                async let renewed = service.exportLeaseHeartbeat.renew(active)
                async let otherRenewed = service.exportLeaseHeartbeat.renew(other)
                async let staleRenewed = service.exportLeaseHeartbeat.renew(stale)
                let (valid, otherValid, staleValid) = try await (renewed, otherRenewed, staleRenewed)
                #expect(valid)
                #expect(otherValid)
                #expect(!staleValid)
            }
            #expect(try await execution.claim(job) == nil)
            #expect(try await execution.claim(otherJob) == nil)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") == nil, "Requires an isolated SQLite test database"))
    func sqliteRetainsFrozenRowsAndCompletedExecution() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let job = try await Self.createJob(on: app.db, sql: sql)
            let lease = try #require(try await StudyExportExecution(sql: sql).claim(job))
            try await Self.sealEmpty(lease, on: app.db)

            for statement: SQLQueryString in [
                "UPDATE study_export_files SET content_descriptor = X'01' WHERE id = \(bind: job)",
                "DELETE FROM study_export_files WHERE id = \(bind: job)",
                "UPDATE study_export_jobs SET membership = X'01' WHERE id = \(bind: job)",
                "DELETE FROM study_export_jobs WHERE id = \(bind: job)",
                "UPDATE study_export_executions SET attempt_id = NULL, lease_expires_at = NULL WHERE id = \(bind: job)",
                "DELETE FROM study_export_executions WHERE id = \(bind: job)",
                "INSERT OR REPLACE INTO study_export_executions (id) VALUES (\(bind: job))",
                """
                INSERT OR REPLACE INTO study_export_jobs (id, study_id, request_id, membership)
                SELECT \(bind: UUID()), study_id, request_id, X'01' FROM study_export_jobs WHERE id = \(bind: job)
                """
            ] {
                await #expect(throws: (any Error).self) { try await sql.raw(statement).run() }
            }
            try await sql.raw("""
                INSERT OR REPLACE INTO study_export_files (id, attempt_id, manifest, record_count, content_descriptor)
                VALUES (\(bind: job), \(bind: lease.attemptID), X'01', 0, X'01')
                """)
                .run()
            let retained = try #require(try await sql.raw("""
                SELECT jobs.membership, files.content_descriptor, e.attempt_id
                FROM study_export_jobs jobs JOIN study_export_files files ON files.id = jobs.id
                    JOIN study_export_executions e ON e.id = jobs.id
                WHERE jobs.id = \(bind: job)
                """)
                .first())
            #expect(try retained.decode(column: "content_descriptor", as: Data.self) == Data([0x32]))
            #expect(try retained.decode(column: "membership", as: Data.self) == Data([0x31]))
            #expect(try retained.decode(column: "attempt_id", as: UUID.self) == lease.attemptID)
        }
    }
}
