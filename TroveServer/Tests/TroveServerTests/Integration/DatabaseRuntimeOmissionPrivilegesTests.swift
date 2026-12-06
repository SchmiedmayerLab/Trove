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


extension DatabaseRuntimePrivilegesTests {
    private static func expectPrivateOmissionGuard(on sql: any SQLDatabase) async throws {
        let helper = try #require(try await sql.raw("""
            SELECT has_function_privilege(current_user, 'public.trove_check_omission_admission_order()', 'EXECUTE') AS allowed
            """)
            .first())
        #expect(try helper.decode(column: "allowed", as: Bool.self) == false)
    }

    static func appendOmission(
        on sql: any SQLDatabase, sourceID: UUID, publication: PublishedStudy, consent: EnrollmentConsent, enrollment: Enrollment
    ) async throws {
        let omissionID = UUID()
        try await CollectionOmissionTests.insertReceipt(id: omissionID, sourceID: sourceID, on: sql)
        try await sql.raw("""
            INSERT INTO collection_omission_reasons (omission_id, ordinal, code, location)
            VALUES (\(bind: omissionID), 0, 'test-reason', 'test-location')
            """)
            .run()
        try await sql.raw("""
            INSERT INTO collection_omission_targets (omission_id, consent_id, enrollment_id, study_id, participant_id,
                publication_id, revision, accepted_at, admission_ordinal)
            VALUES (\(bind: omissionID), \(bind: consent.requireId()), \(bind: enrollment.requireId()), \(bind: enrollment.$study.id),
                \(bind: enrollment.$participant.id), \(bind: publication.requireId()), 1, CURRENT_TIMESTAMP, 1)
            """)
            .run()
        let target = try #require(try await sql.raw("""
            SELECT admission_ordinal FROM collection_omission_targets WHERE omission_id = \(bind: omissionID)
            """)
            .first())
        #expect(try target.decode(column: "admission_ordinal", as: Int64.self) == 1)
    }

    @Test
    func minimallyPrivilegedActualLoginIsAccepted() async throws {
        try await Self.withRuntime { fixture in
            let sql = try #require(fixture.database as? any SQLDatabase)
            let result = try await sql.raw("SELECT current_user::text AS effective, session_user::text AS authenticated").first()
            let row = try #require(result)
            #expect(try row.decode(column: "effective", as: String.self) == fixture.role)
            #expect(try row.decode(column: "authenticated", as: String.self) == fixture.role)
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            for table in [
                "study_delegations", "study_publication_candidates", "source_installations", "source_identity_keys", "source_identity_key_envelopes",
                "collection_omissions", "collection_omission_reasons", "collection_omission_targets"
            ] {
                let permissions = try #require(try await sql.raw("""
                    SELECT has_table_privilege(current_user, \(bind: table), 'SELECT')
                        AND has_table_privilege(current_user, \(bind: table), 'INSERT') AS allowed
                    """)
                    .first())
                #expect(try permissions.decode(column: "allowed", as: Bool.self))
            }
            try await Self.expectPrivateOmissionGuard(on: sql)
            try await sql.raw("UPDATE study_delegations SET revoked_at = CURRENT_TIMESTAMP WHERE false").run()
            let groups = try await Group.query(on: fixture.database).count()
            #expect(groups == 0)
            let event = AuditEvent(
                context: .init(actor: .init(issuer: "https://identity.example/realm", subject: "runtime-participant")),
                action: .sourceRegistered,
                scope: .participantSource(participantID: UUID(), sourceBindingID: UUID()),
                target: .init(id: UUID())
            )
            _ = try await fixture.database.transaction { transaction in
                try await AuditRepository.recordMutation(event, on: transaction)
            }
            let retained = try #require(try await sql.raw("SELECT scope_kind FROM audit_events WHERE id = \(bind: event.id)").first())
            #expect(try retained.decode(column: "scope_kind", as: String.self) == "participant_source")
        }
    }

    @Test(arguments: ["SELECT", "INSERT"], ["collection_omissions", "collection_omission_reasons", "collection_omission_targets"])
    func missingOmissionPrivilegesAreRejected(privilege: String, table: String) async throws {
        try await Self.withRuntime { fixture in
            try await fixture.admin.raw("REVOKE \(unsafeRaw: privilege) ON public.\(ident: table) FROM \(ident: fixture.role)").run()
            await #expect {
                try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            } throws: { ($0 as? Abort)?.status == .internalServerError }
        }
    }
}
