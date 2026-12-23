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
import Vapor
import VaporTesting


struct DatabaseGenerationTests {
    static func store(_ id: UUID, on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        try await sql.raw("INSERT INTO database_generation (id) VALUES (\(bind: id))").run()
    }

    static func expectErased(_ jobs: AuthoringJobFixtures, on database: any Database) async throws {
        for id in jobs.open {
            let job = try #require(try await AuthoringJobRecord.find(id, on: database))
            #expect(job.status == .cancelled && job.source == nil && job.passages == nil && job.candidate == nil)
            #expect(job.attempt == nil && job.leaseUntil == nil)
        }
        let applied = try #require(try await AuthoringJobRecord.find(jobs.applied, on: database))
        #expect(applied.status == .extracted && applied.source != nil && applied.candidate != nil)
        #expect(try await AuthoringJobFixtures.status(of: jobs.cancelled, on: database) == "cancelled")
        #expect(try await AuthoringJobFixtures.status(of: jobs.expired, on: database) == "expired")
        let sql = try #require(database as? any SQLDatabase)
        let events = try await sql.raw("""
            SELECT audit.target_id FROM audit_events audit
            JOIN authoring_jobs job ON job.id = audit.target_id AND job.study_id = audit.study_id
            JOIN studies study ON study.id = job.study_id AND study.group_id = audit.group_id
            WHERE audit.action = 'authoring.job.cancelled' AND audit.outcome = 'succeeded'
                AND audit.actor_issuer = 'urn:trove:system' AND audit.actor_subject = 'restore-reconciliation'
            """)
            .all()
        let targets = try events.map { try $0.decode(column: "target_id", as: UUID.self) }
        #expect(targets.count == jobs.open.count && Set(targets) == Set(jobs.open))
    }

    @Test
    func absentVariableTurnsTheCheckOff() throws {
        #expect(try DatabaseGeneration.configured(environment: [:]) == nil)
        let id = UUID()
        let configured = try DatabaseGeneration.configured(environment: [DatabaseGeneration.variable: id.uuidString.lowercased()])
        #expect(configured == DatabaseGeneration(id: id))
    }

    @Test(arguments: [
        "", " ", "disabled", "6F0B1C55-8A67-4C50-9A5E-2F1C7E0B3D42", "6f0b1c55-8a67-4c50-9a5e-2f1c7e0b3d42 ", "6f0b1c558a674c509a5e2f1c7e0b3d42",
        "00000000-0000-0000-0000-000000000000"
    ])
    func malformedGenerationIsRefused(value: String) {
        #expect(throws: DatabaseGeneration.Failure.invalidConfiguration) {
            try DatabaseGeneration.configured(environment: [DatabaseGeneration.variable: value])
        }
    }

    @Test
    func databaseHoldsAtMostOneGeneration() async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let generation = DatabaseGeneration(id: UUID())
            await #expect(throws: DatabaseGeneration.Failure.missing(configured: generation)) {
                try await generation.requireStored(on: app.db)
            }
            try await Self.store(generation.id, on: app.db)
            try await generation.requireStored(on: app.db)
            let other = DatabaseGeneration(id: UUID())
            await #expect(throws: DatabaseGeneration.Failure.different(configured: other, stored: generation.id)) {
                try await other.requireStored(on: app.db)
            }
            await #expect(throws: (any Error).self) { try await Self.store(other.id, on: app.db) }
            #expect(try await DatabaseGeneration.stored(on: app.db) == generation.id)
        }
    }

    @Test
    func readinessFollowsTheStoredGeneration() async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let generation = DatabaseGeneration(id: UUID())
            DatabaseReadiness.register(on: app, path: ["configured"], generation: generation, lifetime: .zero)
            DatabaseReadiness.register(on: app, path: ["other"], generation: .init(id: UUID()), lifetime: .zero)
            func status(_ path: String) async throws -> HTTPStatus {
                try await app.testing().sendRequest(.GET, path).status
            }
            // Without a configured generation the route does not depend on the row.
            #expect(try await status("\(apiBasePath)/health/ready") == .ok)
            #expect(try await status("configured/ready") == .serviceUnavailable)
            try await Self.store(generation.id, on: app.db)
            #expect(try await status("configured/ready") == .ok)
            #expect(try await status("other/ready") == .serviceUnavailable)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("ALTER TABLE database_generation RENAME TO unavailable_generation").run()
            #expect(try await status("configured/ready") == .serviceUnavailable)
            #expect(try await status("\(apiBasePath)/health/ready") == .ok)
            #expect(try await status("\(apiBasePath)/health") == .ok)
        }
    }

    @Test
    func erasureCancelsEveryUnappliedJobWithOneAuditEvent() async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            let jobs = try await AuthoringJobFixtures.create(on: app.db)
            let context = AuditEvent.Context.restoreReconciliation()
            await #expect(throws: AuditError.transactionRequired) {
                try await StudyService.eraseUnappliedAuthoringJobs(auditContext: context, on: app.db)
            }
            // Two batches cover the five jobs; the third finds none.
            let batches = try await app.db.transaction { transaction in
                var batches: [Int] = []
                for _ in 0..<3 {
                    batches.append(try await StudyService.eraseUnappliedAuthoringJobs(auditContext: context, on: transaction, limit: 3))
                }
                return batches
            }
            #expect(batches == [3, 2, 0])
            try await Self.expectErased(jobs, on: app.db)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") == nil, "SQLite only"))
    func reconciliationRequiresPostgreSQL() async throws {
        try await TestApp.withApp(token: .none) { app, _ in
            await #expect(throws: DatabaseInitialization.Failure.postgresRequired) {
                try await RestoreReconciliation.run(.init(id: UUID()), on: app.db, auditContext: .restoreReconciliation())
            }
            let stored = try await DatabaseGeneration.stored(on: app.db)
            #expect(stored == nil)
        }
    }

    @Test
    func summaryNamesTheGenerationAndTheCounts() throws {
        let id = try #require(UUID(uuidString: "6F0B1C55-8A67-4C50-9A5E-2F1C7E0B3D42"))
        #expect(RestoreCommand.summary(.init(erasedJobs: 4, settledReservations: 2), generation: .init(id: id)) == """
            Restore reconciled: database generation 6f0b1c55-8a67-4c50-9a5e-2f1c7e0b3d42, 4 authoring jobs erased, 2 inference reservations settled.
            """)
    }
}
