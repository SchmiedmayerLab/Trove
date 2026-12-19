// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import PostgresNIO
import SQLKit
import Testing
@testable import TroveServer
import Vapor


struct TaskObservationWriterTransactionTests {
    private enum ReplyLost: Error { case undecodableAcknowledgement }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil), arguments: [false, true])
    func cancellationBeforeOrAfterCommitSubmission(commitDispatched: Bool) async throws {
        try await TestApp.withApp(postgresConnectionsPerEventLoop: 4) { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("CREATE TABLE writer_cancellation_probe (id bigint PRIMARY KEY)").run()
            if commitDispatched {
                try await Self.deferWaitUntilCommit(on: sql)
            }
            let key = Int64.random(in: 1...Int64(Int32.max))
            let task = try await app.db.transaction { blocker in
                let blocker = try #require(blocker as? any SQLDatabase)
                try await blocker.raw("SELECT pg_advisory_xact_lock(\(bind: key))").run()
                let write = Task {
                    try await TaskObservationWorkerWriter.transaction(on: app.db) { connection in
                        try await connection.raw("INSERT INTO writer_cancellation_probe VALUES (\(bind: key))").run()
                        if !commitDispatched {
                            try await connection.raw("SELECT pg_advisory_xact_lock(\(bind: key))").run()
                        }
                    }
                }
                do {
                    try await Self.waitForWriter(key: key, commitDispatched: commitDispatched, on: sql)
                } catch {
                    write.cancel()
                    throw error
                }
                write.cancel()
                return write
            }
            if commitDispatched {
                try await task.value
            } else {
                await #expect(throws: CancellationError.self) { try await task.value }
            }
            let rows = try await sql.raw("SELECT id FROM writer_cancellation_probe").all()
            #expect(try rows.map { try $0.decode(column: "id", as: Int64.self) } == (commitDispatched ? [key] : []))
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil))
    func lostCommitReplyAndServerRollbackStayDistinct() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let postgres = try #require(app.db as? any PostgresDatabase)
            try await sql.raw("CREATE TABLE writer_commit_probe (id int PRIMARY KEY)").run()
            let probe = postgres.withConnection { connection in
                connection.eventLoop.makeFutureWithTask {
                    let database = connection.sql(queryLogLevel: nil)
                    try await database.raw("BEGIN").run()
                    try await database.raw("INSERT INTO writer_commit_probe VALUES (1)").run()
                    await #expect(throws: TaskObservationWorkerWriter.CommitFailure.uncertain) {
                        try await TaskObservationWorkerWriter.confirmCommit {
                            _ = try await connection.query("COMMIT", logger: postgres.logger).get()
                            throw ReplyLost.undecodableAcknowledgement
                        }
                    }
                    try await database.raw("BEGIN").run()
                    try await database.raw("INSERT INTO writer_commit_probe VALUES (2)").run()
                    await #expect(throws: PSQLError.self) {
                        try await database.raw("INSERT INTO writer_commit_probe VALUES (2)").run()
                    }
                    await #expect(throws: TaskObservationWorkerWriter.CommitFailure.rolledBack) {
                        try await TaskObservationWorkerWriter.confirmCommit {
                            try await connection.query("COMMIT", logger: postgres.logger).get().metadata.command
                        }
                    }
                }
            }
            try await probe.get()
            let rows = try await sql.raw("SELECT id FROM writer_commit_probe ORDER BY id").all()
            #expect(try rows.map { try $0.decode(column: "id", as: Int.self) } == [1])
        }
    }
}


extension TaskObservationWriterTransactionTests {
    private static func deferWaitUntilCommit(on sql: any SQLDatabase) async throws {
        try await sql.raw("""
            CREATE FUNCTION writer_cancellation_wait() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
                PERFORM pg_advisory_xact_lock(NEW.id::bigint);
                RETURN NEW;
            END;
            $$;
            """)
            .run()
        try await sql.raw("""
            CREATE CONSTRAINT TRIGGER writer_cancellation_wait AFTER INSERT ON writer_cancellation_probe
            DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION writer_cancellation_wait()
            """)
            .run()
    }

    private static func waitForWriter(
        key: Int64, commitDispatched: Bool, on sql: any SQLDatabase
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let row = try #require(try await sql.raw("""
                SELECT EXISTS (
                    SELECT 1 FROM pg_catalog.pg_locks l JOIN pg_catalog.pg_stat_activity a ON a.pid = l.pid
                    WHERE l.locktype = 'advisory' AND a.datname = current_database()
                        AND l.classid = 0 AND l.objid = \(bind: key)::oid AND NOT l.granted
                        AND (a.query = 'COMMIT') = \(bind: commitDispatched)
                ) AS waiting
                """)
                .first())
            if try row.decode(column: "waiting", as: Bool.self) {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Abort(.internalServerError, reason: "The synthetic writer did not reach the observed lock")
    }
}
