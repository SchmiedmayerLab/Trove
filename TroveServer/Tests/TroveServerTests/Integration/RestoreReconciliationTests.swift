//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
import PostgresNIO
import SQLKit
import Testing
@testable import TroveServer
import Vapor


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires an isolated PostgreSQL test database"))
struct RestoreReconciliationTests {
    private typealias Privileges = DatabaseRuntimePrivilegesTests

    enum FailedWrite: CaseIterable {
        /// The first audit row, after the first jobs were erased.
        case audit
        /// The last write of the transaction.
        case generation
    }

    /// An open and a measured hosted authoring attempt, and an open connection check, of one allowance.
    private struct Reservations {
        static let allowance = "restore-pool"

        let open = UUID()
        let measured = UUID()
        let check = UUID()

        /// Restored rows, written without the admission triggers that require a live connection and its approvals.
        func seed(jobs: AuthoringJobFixtures, on database: any Database) async throws {
            let digest = String(repeating: "a", count: 64)
            try await database.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await sql.raw("SET LOCAL session_replication_role = 'replica'").run()
                try await sql.raw("INSERT INTO hosted_authoring_allowance_limits VALUES (\(bind: Self.allowance), 10000, 10000)").run()
                for (id, job, isMeasured) in [(open, jobs.open[2], false), (measured, jobs.applied, true)] {
                    try await sql.raw("""
                        INSERT INTO hosted_authoring_attempts (audit_id, job_id, request_id, component_id, source_digest, passages_digest,
                            questionnaire_digest, approval_id, credential_id, route_id, route_generation, allowance_id,
                            reserved_at, reserved_input, reserved_output, settlement_digest, settled_at, outcome, measured_input, measured_output)
                        VALUES (\(bind: id), \(bind: job), \(bind: UUID()), \(bind: UUID()), \(bind: digest), \(bind: digest),
                            \(bind: digest), \(bind: UUID()), \(bind: UUID()), 'restored', 1, \(bind: Self.allowance), 1700000000, 1000, 100,
                            \(bind: digest), \(bind: isMeasured ? 1_700_000_001 : nil), \(bind: isMeasured ? "measured" : nil),
                            \(bind: isMeasured ? 5 : nil), \(bind: isMeasured ? 3 : nil))
                        """)
                        .run()
                }
                try await sql.raw("""
                    INSERT INTO inference_connection_check_attempts (audit_id, credential_id, route_id, route_generation, route_revision,
                        evidence_sha256, upstream_allowance_id, reserved_at, reserved_input, reserved_output, settlement_digest)
                    VALUES (\(bind: check), \(bind: UUID()), 'restored', 1, 'reviewed', \(bind: digest), \(bind: Self.allowance), 1700000000,
                        \(literal: InferenceConnectionCheck.inputTokenLimit), \(literal: InferenceConnectionCheck.outputTokenLimit), \(bind: digest))
                    """)
                    .run()
            }
        }

        func expectSettled(on sql: any SQLDatabase) async throws {
            let rows = try await sql.raw("""
                SELECT audit_id FROM hosted_authoring_attempts WHERE outcome = 'uncertain' AND settled_at IS NOT NULL
                    AND measured_input IS NULL AND measured_output IS NULL
                UNION ALL
                SELECT audit_id FROM inference_connection_check_attempts WHERE result = 'uncertain' AND settled_at IS NOT NULL
                    AND measured_input IS NULL AND measured_output IS NULL
                """)
                .all()
            #expect(try Set(rows.map { try $0.decode(column: "audit_id", as: UUID.self) }) == [open, check])
            let kept = try await sql.raw("""
                SELECT 1 FROM hosted_authoring_attempts WHERE audit_id = \(bind: measured) AND outcome = 'measured'
                    AND measured_input = 5 AND measured_output = 3 AND settled_at = 1700000001
                """)
                .first()
            #expect(kept != nil)
            // Both are charged on the day of their reservation, next to the five measured tokens, and not on the day of the restore.
            let settled = try #require(try await sql.raw("SELECT settled_at FROM hosted_authoring_attempts WHERE audit_id = \(bind: open)").first())
            let restored = try Int(settled.decode(column: "settled_at", as: Int64.self))
            let free = 10_000 - 1_000 - InferenceConnectionCheck.inputTokenLimit - 5
            for (instant, input, fits) in [(1_700_000_000, free, true), (1_700_000_000, free + 1, false), (restored, 10_000, true)] {
                let capacity = InferenceLedgerSchema.hasCapacity(
                    allowance: "'restore-pool'", day: "\(literal: instant - instant % 86_400)", input: "\(literal: input)", output: "1"
                )
                let row = try #require(try await sql.raw("SELECT \(capacity) AS fits").first())
                #expect(try row.decode(column: "fits", as: Bool.self) == fits)
            }
            #expect(try await InferenceConnectionCheckSchema.hasCapacity(allowanceID: Self.allowance, on: sql))
        }

        func expectOpen(on sql: any SQLDatabase) async throws {
            let row = try #require(try await sql.raw("""
                SELECT (SELECT count(*) FROM hosted_authoring_attempts WHERE settled_at IS NULL)
                    + (SELECT count(*) FROM inference_connection_check_attempts WHERE settled_at IS NULL) AS count
                """)
                .first())
            #expect(try row.decode(column: "count", as: Int.self) == 2)
        }
    }

    private static func run(
        _ generation: DatabaseGeneration, on database: any Database, operatedBy restoreOperator: RestoreOperator? = nil
    ) async throws -> RestoreReconciliation.Outcome {
        try await RestoreReconciliation.run(generation, on: database, auditContext: .restoreReconciliation(), operatedBy: restoreOperator)
    }

    /// Runs `body` with the runtime login in an application of its own, then waits until its sessions have ended.
    private static func withRuntimeLogin(
        _ fixture: Privileges.RuntimeFixture, _ body: @Sendable (any Database) async throws -> Void
    ) async throws {
        try await Privileges.withLogin(role: fixture.role, password: fixture.password, databaseName: fixture.databaseName) { try await body($0.db) }
        try await fixture.admin.raw("SELECT pg_terminate_backend(pid, 10000) FROM pg_stat_activity WHERE usename = \(bind: fixture.role)").run()
    }

    private static func reconciliationAudits(on sql: any SQLDatabase) async throws -> [String] {
        try await sql.raw("""
            SELECT lower(CAST(target_id AS TEXT)) || '/' || target_version AS entry FROM audit_events
            WHERE action = 'restore.reconciled' AND scope_kind = 'platform' AND actor_subject = 'restore-reconciliation'
            ORDER BY occurred_at
            """)
            .all(decodingColumn: "entry", as: String.self)
    }

    /// The database default of repeatable read must not reach the ledger, whose guards require read committed.
    @Test(arguments: [false, true])
    func reconciliationRunsWithEitherDefaultIsolation(repeatableRead: Bool) async throws {
        try await TestApp.withApp(token: .none, repeatableReadDefault: repeatableRead) { app, _ in
            let jobs = try await AuthoringJobFixtures.create(on: app.db)
            let reservations = Reservations()
            try await reservations.seed(jobs: jobs, on: app.db)
            let generation = DatabaseGeneration(id: UUID())
            #expect(try await Self.run(generation, on: app.db) == .init(erasedJobs: jobs.open.count, settledReservations: 2))
            #expect(try await DatabaseGeneration.stored(on: app.db) == generation.id)
        }
    }

    @Test
    func serverIsRefusedUntilReconciliationSettledTheRestoredWork() async throws {
        try await Privileges.withRuntime { fixture in
            let database = fixture.operatorDatabase
            let jobs = try await AuthoringJobFixtures.create(on: database)
            let reservations = Reservations()
            try await reservations.seed(jobs: jobs, on: database)
            let replaced = DatabaseGeneration(id: UUID())
            try await DatabaseGenerationTests.store(replaced.id, on: database)
            let generation = DatabaseGeneration(id: UUID())
            try await Self.withRuntimeLogin(fixture) { runtime in
                await #expect(throws: DatabaseGeneration.Failure.different(configured: generation, stored: replaced.id)) {
                    try await generation.requireStored(on: runtime)
                }
                // The session of the replaced server is still connected.
                await #expect { try await Self.run(generation, on: database) } throws: { $0 is RestoreReconciliation.Failure }
            }
            #expect(try await DatabaseGeneration.stored(on: database) == replaced.id)
            try await reservations.expectOpen(on: fixture.admin)
            #expect(try await AuthoringJobFixtures.status(of: jobs.open[0], on: database) != "cancelled")

            #expect(try await Self.run(generation, on: database) == .init(erasedJobs: jobs.open.count, settledReservations: 2))
            try await DatabaseGenerationTests.expectErased(jobs, on: database)
            try await reservations.expectSettled(on: fixture.admin)
            let audits = ["\(generation)/erased-jobs/\(jobs.open.count)/settled-reservations/2"]
            #expect(try await Self.reconciliationAudits(on: fixture.admin) == audits)
            try await generation.requireStored(on: fixture.database)

            // A repeated run succeeds while the server is connected. It also keeps the work that the server accepted in between.
            let study = try #require(try await Study.query(on: database).first())
            let accepted = try await AuthoringJobFixtures.create(study: study, on: database)
            #expect(try await Self.run(generation, on: database) == .init())
            #expect(try await AuthoringJobFixtures.status(of: accepted, on: database) == "queued")
            try await DatabaseGenerationTests.expectErased(jobs, on: database)
            try await reservations.expectSettled(on: fixture.admin)
            #expect(try await Self.reconciliationAudits(on: fixture.admin) == audits)
        }
    }

    @Test(arguments: [DatabaseRuntimePrivileges.Mode.serving, .cleanup])
    func eachRuntimeLoginRequiresTheStoredGenerationAndCannotWriteIt(mode: DatabaseRuntimePrivileges.Mode) async throws {
        try await Privileges.withRuntime(mode: mode) { fixture in
            let generation = DatabaseGeneration(id: UUID())
            try await Self.withRuntimeLogin(fixture) { runtime in
                await #expect(throws: DatabaseGeneration.Failure.missing(configured: generation)) { try await generation.requireStored(on: runtime) }
                await #expect { try await Self.run(generation, on: fixture.operatorDatabase) } throws: { $0 is RestoreReconciliation.Failure }
            }
            #expect(try await Self.run(generation, on: fixture.operatorDatabase) == .init())
            #expect(try await Self.reconciliationAudits(on: fixture.admin) == ["\(generation)/erased-jobs/0/settled-reservations/0"])
            try await DatabaseRuntimePrivileges.validate(on: fixture.database, mode: mode)
            try await generation.requireStored(on: fixture.database)
            let other = DatabaseGeneration(id: UUID())
            await #expect(throws: DatabaseGeneration.Failure.different(configured: other, stored: generation.id)) {
                try await other.requireStored(on: fixture.database)
            }

            let runtime = try #require(fixture.database as? any SQLDatabase)
            let writes: [SQLQueryString] = [
                "INSERT INTO database_generation (id) VALUES (\(bind: other.id))",
                "UPDATE database_generation SET id = \(bind: other.id)",
                "DELETE FROM database_generation"
            ]
            for write in writes {
                await #expect { try await runtime.raw(write).run() } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            }
            await #expect(throws: (any Error).self) { try await Self.run(other, on: fixture.database) }
            #expect(try await DatabaseGeneration.stored(on: fixture.operatorDatabase) == generation.id)
        }
    }

    /// A server that starts during the run must not read the generation that the run replaces.
    @Test
    func aStartingServerWaitsForTheRunAndThenReadsTheNewGeneration() async throws {
        try await Privileges.withRuntime { fixture in
            try await DatabaseGenerationTests.store(UUID(), on: fixture.operatorDatabase)
            let generation = DatabaseGeneration(id: UUID())
            try await fixture.operatorDatabase.transaction { transaction in
                let outcome = try await Self.run(generation, on: transaction)
                #expect(outcome == .init())
                await #expect {
                    try await fixture.database.transaction { starting in
                        let sql = try #require(starting as? any SQLDatabase)
                        try await sql.raw("SET LOCAL lock_timeout = '200ms'").run()
                        try await generation.requireStored(on: starting)
                    }
                } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "55P03" }
            }
            try await generation.requireStored(on: fixture.database)
            // With the generation recorded, a repeated run returns without waiting for a server that reads it.
            try await fixture.database.transaction { reading in
                try await generation.requireStored(on: reading)
                #expect(try await Self.run(generation, on: fixture.operatorDatabase) == .init())
            }
        }
    }

    /// The deployed owner of the schema is no superuser. A predefined role without access to statistics stands in for it.
    @Test
    func anUnprivilegedRoleSeesTheSessionsOfTheRuntimeLogin() async throws {
        try await Privileges.withRuntime { fixture in
            #expect(try await RestoreReconciliation.runtimeSessions(on: fixture.admin) == 0)
            try await Self.withRuntimeLogin(fixture) { runtime in
                #expect(try await DatabaseGeneration.stored(on: runtime) == nil)
                try await fixture.operatorDatabase.transaction { transaction in
                    let sql = try #require(transaction as? any SQLDatabase)
                    try await sql.raw("SET LOCAL ROLE pg_checkpoint").run()
                    #expect(try await RestoreReconciliation.runtimeSessions(on: sql) > 0)
                }
            }
            #expect(try await RestoreReconciliation.runtimeSessions(on: fixture.admin) == 0)
        }
    }

    @Test(arguments: [
        "GRANT INSERT ON public.database_generation TO", "GRANT UPDATE ON public.database_generation TO",
        "GRANT UPDATE (id) ON public.database_generation TO", "GRANT DELETE ON public.database_generation TO",
        "GRANT TRUNCATE ON public.database_generation TO", "REVOKE SELECT ON public.database_generation FROM"
    ], [DatabaseRuntimePrivileges.Mode.serving, .cleanup])
    func otherGenerationPrivilegesAreRejectedAtStart(change: String, mode: DatabaseRuntimePrivileges.Mode) async throws {
        try await Privileges.withRuntime(mode: mode) { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database, mode: mode)
            try await fixture.admin.raw("\(unsafeRaw: change) \(ident: fixture.role)").run()
            await Privileges.expectRejected(on: fixture.database, mode: mode)
        }
    }

    @Test
    func onlyTheSchemaOwnerSettlesWithoutAProof() async throws {
        try await Privileges.withRuntime { fixture in
            let jobs = try await AuthoringJobFixtures.create(on: fixture.operatorDatabase)
            let reservations = Reservations()
            try await reservations.seed(jobs: jobs, on: fixture.operatorDatabase)
            await #expect {
                try await fixture.database.transaction { try await HostedAuthoringUsage.settleOpenReservations(on: $0) }
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "23514" }
            // The owner needs the proof for every other outcome.
            await #expect {
                try await fixture.admin.raw("""
                    UPDATE hosted_authoring_attempts SET settled_at = 1700000002, outcome = 'not_sent', measured_input = 0, measured_output = 0
                    WHERE audit_id = \(bind: reservations.open)
                    """)
                    .run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "23514" }
            try await reservations.expectOpen(on: fixture.admin)
        }
    }
}


extension RestoreReconciliationTests {
    /// Only the event of the reconciliation names the operator, once. The events of the erased jobs belong to a study.
    @Test
    func theAuditEventNamesTheOperatorAndTheRecordsOnce() async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let jobs = try await AuthoringJobFixtures.create(on: app.db)
            let generation = DatabaseGeneration(id: UUID())
            let first = try RestoreOperatorTests.restoreOperator(session: "operator")
            #expect(try await Self.run(generation, on: app.db, operatedBy: first).erasedJobs == jobs.open.count)
            let second = try RestoreOperatorTests.restoreOperator(session: "colleague")
            #expect(try await Self.run(generation, on: app.db, operatedBy: second) == .init())
            let initiators = try await sql.raw("""
                SELECT action || ' ' || initiator_issuer || ' ' || initiator_subject AS entry FROM audit_events
                WHERE actor_subject = 'restore-reconciliation' AND initiator_subject IS NOT NULL
                """)
                .all(decodingColumn: "entry", as: String.self)
            #expect(initiators == ["restore.reconciled urn:trove:aws \(first.arn)"])
            #expect(try await Self.reconciliationAudits(on: sql) == [
                "\(generation)/erased-jobs/\(jobs.open.count)/settled-reservations/0/records/\(first.records)"
            ])
        }
    }

    /// Other platform events have no initiator, and an initiator has an issuer and a subject.
    @Test(arguments: [
        "'restore.reconciled', 'urn:trove:aws', NULL", "'restore.reconciled', NULL, 'operator'",
        "'inference.platform.default.changed', 'urn:trove:aws', 'operator'"
    ])
    func theSchemaAdmitsAnInitiatorOnlyForTheReconciliation(event: String) async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            await #expect {
                try await sql.raw("""
                    INSERT INTO audit_events (id, occurred_at, actor_issuer, actor_subject, action, initiator_issuer, initiator_subject,
                        scope_kind, target_id, outcome, correlation_id)
                    VALUES (\(bind: UUID()), now(), 'urn:trove:system', 'restore-reconciliation', \(unsafeRaw: event),
                        'platform', \(bind: UUID()), 'succeeded', \(bind: UUID()))
                    """)
                    .run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.constraintName] == "audit_events_scope" }
        }
    }

    @Test(arguments: FailedWrite.allCases)
    func failureLeavesTheRestoredDatabaseUnchanged(write: FailedWrite) async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let jobs = try await AuthoringJobFixtures.create(on: app.db)
            let reservations = Reservations()
            try await reservations.seed(jobs: jobs, on: app.db)
            let before = try await sql.raw("SELECT id FROM audit_events").all().count
            switch write {
            case .audit: try await TestDatabase.rejectAuditInserts(on: app.db)
            case .generation: try await sql.raw("ALTER TABLE database_generation ADD CONSTRAINT refused CHECK (false)").run()
            }
            await #expect(throws: (any Error).self) { try await Self.run(.init(id: UUID()), on: app.db) }
            #expect(try await DatabaseGeneration.stored(on: app.db) == nil)
            #expect(try await sql.raw("SELECT id FROM audit_events").all().count == before)
            let statuses = try await AuthoringJobRecord.query(on: app.db).filter(\.$id ~~ jobs.open).all().map(\.status.rawValue)
            #expect(statuses.sorted() == ["extracted", "extracted", "extracting", "queued", "unsupported"])
            try await reservations.expectOpen(on: sql)
        }
    }
}
