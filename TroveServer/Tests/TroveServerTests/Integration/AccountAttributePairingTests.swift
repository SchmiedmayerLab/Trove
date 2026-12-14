//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import FluentPostgresDriver
import FluentSQLiteDriver
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension AccountAttributeTests {
    private enum Mismatch: CaseIterable {
        case action, target, study, group, outcome, consentRevision
    }

    private struct Pair: Equatable {
        let auditID: UUID
        let receiptID: UUID
        let studyID: UUID
        let groupID: UUID
        let participantID: UUID
        let enrollmentID: UUID
        let consentID: UUID
        let observationID: UUID

        init(on sql: any SQLDatabase) async throws {
            let rows = try await sql.raw("""
                SELECT a.id, a.group_id, d.* FROM account_attribute_disclosures d
                JOIN audit_events a ON a.action = 'account.attribute.disclosed' AND a.target_id = d.receipt_id
                    AND a.study_id = d.study_id AND a.outcome = 'disclosure_intent'
                JOIN studies s ON s.id = d.study_id AND s.group_id = a.group_id
                JOIN enrollments e ON e.id = d.enrollment_id AND e.study_id = s.id AND e.participant_id = d.participant_id
                JOIN enrollment_consents c ON c.id = d.consent_id AND c.enrollment_id = e.id AND c.revision = e.current_revision
                JOIN account_attribute_observations o ON o.observation_id = d.observation_id AND o.participant_id = d.participant_id
                """)
                .all()
            try #require(rows.count == 1)
            let row = try #require(rows.first)
            auditID = try row.decode(column: "id", as: UUID.self)
            receiptID = try row.decode(column: "receipt_id", as: UUID.self)
            studyID = try row.decode(column: "study_id", as: UUID.self)
            groupID = try row.decode(column: "group_id", as: UUID.self)
            participantID = try row.decode(column: "participant_id", as: UUID.self)
            enrollmentID = try row.decode(column: "enrollment_id", as: UUID.self)
            consentID = try row.decode(column: "consent_id", as: UUID.self)
            observationID = try row.decode(column: "observation_id", as: UUID.self)
        }

        func insert(changing mismatch: Mismatch, staleConsent: UUID, on sql: any SQLDatabase) async throws {
            let receipt = UUID()
            let action: AuditEvent.Action = mismatch == .action ? .consentPDFDisclosure : .accountAttributeDisclosed
            let target = mismatch == .target ? UUID() : receipt
            let study = mismatch == .study ? UUID() : studyID
            let group = mismatch == .group ? UUID() : groupID
            let outcome = mismatch == .outcome ? "succeeded" : "disclosure_intent"
            let consent = mismatch == .consentRevision ? staleConsent : consentID
            try await sql.raw("""
                INSERT INTO audit_events (id, occurred_at, actor_issuer, actor_subject, action, scope_kind, study_id, group_id,
                    target_id, outcome, correlation_id)
                VALUES (\(bind: UUID()), \(bind: Date()), 'fixture', 'reader', \(bind: action.rawValue), 'study',
                    \(bind: study), \(bind: group), \(bind: target), \(bind: outcome), \(bind: UUID()))
                """)
                .run()
            try await sql.raw("""
                INSERT INTO account_attribute_disclosures (receipt_id, participant_id, observation_id, consent_id, enrollment_id, study_id)
                VALUES (\(bind: receipt), \(bind: participantID), \(bind: observationID), \(bind: consent), \(bind: enrollmentID), \(bind: studyID))
                """)
                .run()
        }
    }

    static func isDisclosureProvenanceFailure(_ error: any Error) -> Bool {
        let message = "Disclosure requires matching observation, consent and audit"
        if let postgres = error as? PSQLError {
            return postgres.serverInfo?[.sqlState] == "23503" && postgres.serverInfo?[.message] == message
        }
        let sqlite = error as? SQLiteError
        return sqlite?.reason == .constraintTriggerFailed && sqlite?.message == message
    }

    @Test
    func receiptRejectsEachMismatchedField() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await Self.acceptScope(fixture: fixture, on: app)
            _ = try await Self.discloseBloodType(fixture: fixture, app: app, as: Self.reader)
            let sql = try #require(app.db as? any SQLDatabase)
            let pair = try await Pair(on: sql)
            let audits = try await sql.raw("SELECT id FROM audit_events").all().count
            try #require(fixture.consentIDs[0] != pair.consentID)
            for mismatch in Mismatch.allCases {
                await #expect("Mismatch: \(mismatch)") {
                    try await app.db.transaction { transaction in
                        try await pair.insert(changing: mismatch, staleConsent: fixture.consentIDs[0], on: #require(transaction as? any SQLDatabase))
                    }
                } throws: { Self.isDisclosureProvenanceFailure($0) }
                #expect(try await sql.raw("SELECT id FROM audit_events").all().count == audits)
                #expect(try await sql.raw("SELECT receipt_id FROM account_attribute_disclosures").all().count == 1)
            }
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") == nil, "SQLite replacement behavior"))
    func replacingAnAuditByReceiptPreservesTheCommittedPair() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            try await Self.acceptScope(fixture: fixture, on: app)
            _ = try await Self.discloseBloodType(fixture: fixture, app: app, as: Self.reader)
            let sql = try #require(app.db as? any SQLDatabase)
            let pair = try await Pair(on: sql)
            try await app.db.transaction { transaction in
                let writer = try #require(transaction as? any SQLDatabase)
                try await writer.raw("PRAGMA recursive_triggers = OFF").run()
                await #expect {
                    try await writer.raw("""
                        INSERT OR REPLACE INTO audit_events (id, occurred_at, actor_issuer, actor_subject, action,
                            scope_kind, study_id, group_id, target_id, outcome, correlation_id)
                        SELECT \(bind: UUID()), occurred_at, actor_issuer, actor_subject, action, scope_kind, study_id,
                            group_id, target_id, outcome, correlation_id FROM audit_events WHERE id = \(bind: pair.auditID)
                        """)
                        .run()
                } throws: {
                    ($0 as? SQLiteError)?.reason == .constraintTriggerFailed && ($0 as? SQLiteError)?.message == "Audit history is append-only"
                }
            }
            #expect(try await Pair(on: sql) == pair)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires an isolated PostgreSQL serving role"))
    func servingRoleDisclosesWithInsertOnlyReceiptAccess() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { runtime in
            let fixture = try await ClinicalEventStoreTests.prepare(on: runtime.operatorApp)
            try await Self.acceptScope(fixture: fixture, on: runtime.operatorApp)
            try await configureServices(
                for: runtime.runtimeApp,
                storageProvider: InMemoryObjectStorageProvider(),
                validator: FHIRValidationClient(application: runtime.runtimeApp),
                sourceKeyring: TestApp.sourceKeyring(),
                studyCanonicalBase: TestApp.studyCanonicalBase
            )
            let writer = try #require(runtime.database as? any SQLDatabase)
            await #expect {
                try await writer.raw("SELECT receipt_id FROM account_attribute_disclosures").all()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            let disclosed = try await Self.discloseBloodType(fixture: fixture, app: runtime.runtimeApp, as: Self.reader)
            #expect(disclosed.value == "2")
            let pair = try await Pair(on: runtime.admin)
            #expect(pair.studyID == fixture.studyIDs[0])
            #expect(pair.enrollmentID == fixture.enrollmentIDs[0])
            #expect(pair.participantID == fixture.source.participantID)
        }
    }
}
