// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension CollectionOmissionTests {
    private static func waitForClosureFence(on sql: any SQLDatabase) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline {
            let waiting = try await sql.raw("""
                SELECT 1 FROM pg_locks WHERE NOT granted AND pg_backend_pid() = ANY(pg_blocking_pids(pid)) LIMIT 1
                """)
                .first()
            if waiting != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(Bool(false), "The omission admission did not wait for the lifecycle writer")
    }

    private static func expectClosureRefusals(
        studies: [Int], fixture: ClinicalEventStoreTests.Fixture, on app: Application
    ) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let rows = try await sql.raw("SELECT study_id, target_id, target_version FROM audit_events WHERE action = 'study.data.refused'").all()
        #expect(rows.count == studies.count)
        for index in Set(studies) {
            let matching = try rows.filter {
                try $0.decode(column: "study_id", as: UUID.self) == fixture.studyIDs[index]
                    && $0.decode(column: "target_id", as: UUID.self) == fixture.consentIDs[index]
                    && $0.decode(column: "target_version", as: String.self) == "1"
            }
            #expect(matching.count == studies.filter { $0 == index }.count)
        }
    }

    @Test
    func collectionClosurePreservesReceiptsAndRetainsOnlyOpenTargets() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let retained = Self.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            let onlyOpen = Self.omission(source: fixture.source, consents: [fixture.consentIDs[1]])
            let shared = Self.omission(source: fixture.source, consents: fixture.consentIDs)
            let initial = try await Self.submit([retained, onlyOpen], fixture: fixture, on: app)
            let historicalReceipt = try #require(initial.first?.receipt)
            let openReceipt = try #require(initial.last?.receipt)
            try await StudyLifecycleFixture.closeDataCollection(fixture.studyIDs[0], on: app.db)

            var expanded = onlyOpen
            expanded.consentIds = fixture.consentIDs.map { $0.uuidString.lowercased() }
            let results = try await Self.submit([retained, expanded, shared], fixture: fixture, on: app)
            #expect(results.map(\.status) == [nil, nil, nil])
            #expect(results[0].receipt == historicalReceipt)
            var mixedReceipt = openReceipt
            mixedReceipt.closedConsentIds = retained.consentIds
            #expect(results[1].receipt == mixedReceipt)
            let sharedReceipt = try #require(results[2].receipt)
            #expect(sharedReceipt.omissionId == shared.omissionId)
            #expect(sharedReceipt.retainedConsentIds == onlyOpen.consentIds)
            #expect(sharedReceipt.closedConsentIds == retained.consentIds)
            let retry = try await Self.submit([expanded, shared], fixture: fixture, on: app)
            #expect(retry.map(\.receipt) == [mixedReceipt, sharedReceipt])
            let sql = try #require(app.db as? any SQLDatabase)
            let sharedID = try shared.omissionId.requireId()
            let targets = try await sql.raw("""
                SELECT t.consent_id FROM collection_omission_targets t JOIN collection_omissions o ON o.id = t.omission_id
                WHERE o.omission_id = \(bind: sharedID)
                """)
                .all()
            #expect(try targets.map { try $0.decode(column: "consent_id", as: UUID.self) } == [fixture.consentIDs[1]])
            #expect(try await Self.count("collection_omission_targets", on: app) == 3)
            #expect(try await Self.auditCount("collection.omission.accepted", on: app) == 3)
            try await Self.expectClosureRefusals(studies: [0, 0, 0, 0], fixture: fixture, on: app)
        }
    }

    @Test
    func allClosedCommitsEachRefusalAndCreatesNoOmissionEvidence() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let retained = Self.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            _ = try #require(try await Self.submit([retained], fixture: fixture, on: app).first?.receipt)
            let newOmission = Self.omission(source: fixture.source, consents: fixture.consentIDs)
            for study in fixture.studyIDs {
                try await StudyLifecycleFixture.closeDataCollection(study, on: app.db)
            }
            var existingWithOnlyNewTarget = retained
            existingWithOnlyNewTarget.consentIds = [fixture.consentIDs[1].uuidString.lowercased()]
            let submissions = [newOmission, existingWithOnlyNewTarget]
            let refused = try await Self.submit(submissions, fixture: fixture, on: app)
            #expect(refused.count == submissions.count)
            for (submission, result) in zip(submissions, refused) {
                guard case .refused(let problem) = result else {
                    Issue.record("Expected a collection closure problem")
                    continue
                }
                let source = fixture.source.id.uuidString.lowercased()
                let targets = submission.consentIds.sorted().joined(separator: ",")
                #expect(problem.status == 410)
                #expect(problem.omissionClosure == "urn:trove:omission-closure:\(source):\(submission.omissionId):\(targets)")
            }
            #expect(try await Self.count("collection_omissions", on: app) == 1)
            #expect(try await Self.count("collection_omission_reasons", on: app) == 1)
            #expect(try await Self.count("collection_omission_targets", on: app) == 1)
            #expect(try await Self.auditCount("collection.omission.accepted", on: app) == 1)
            try await Self.expectClosureRefusals(studies: [0, 1, 1], fixture: fixture, on: app)
        }
    }

    @Test(arguments: [AuditEvent.Action.studyDataRefused, .collectionOmissionAccepted])
    func mandatoryAuditFailureRollsBackMixedAdmission(action: AuditEvent.Action) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await StudyLifecycleFixture.closeDataCollection(fixture.studyIDs[0], on: app.db)
            try await TaskCompletionFixture.failAudit(action, on: app)
            let entry = Self.omission(source: fixture.source, consents: fixture.consentIDs)
            let result = try #require(try await Self.submit([entry], fixture: fixture, on: app).first)
            guard case .refused(let refusal) = result else {
                Issue.record("Audit failure must refuse the whole omission")
                return
            }
            #expect([409, 500].contains(refusal.status) && refusal.omissionClosure == nil)
            for table in ["collection_omissions", "collection_omission_reasons", "collection_omission_targets"] {
                #expect(try await Self.count(table, on: app) == 0)
            }
            #expect(try await Self.auditCount("study.data.refused", on: app) == 0)
            #expect(try await Self.auditCount("collection.omission.accepted", on: app) == 0)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL row locks"))
    func waitingOmissionSeesTheCommittedCollectionClosure() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let entry = Self.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            let pending = try await app.db.transaction { database in
                let sql = try #require(database as? any SQLDatabase)
                try await StudyLifecycleFixture.closeDataCollection(fixture.studyIDs[0], on: database)
                let submission = Task { try await Self.submit([entry], fixture: fixture, on: app) }
                do {
                    try await Self.waitForClosureFence(on: sql)
                    return submission
                } catch {
                    submission.cancel()
                    throw error
                }
            }
            let result = try #require(try await pending.value.first)
            #expect(result.status == 410 && result.receipt == nil)
            #expect(try await Self.count("collection_omissions", on: app) == 0)
            try await Self.expectClosureRefusals(studies: [0], fixture: fixture, on: app)
        }
    }
}
