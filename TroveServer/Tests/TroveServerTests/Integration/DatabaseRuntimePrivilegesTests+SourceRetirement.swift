// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension DatabaseRuntimePrivilegesTests {
    private static func retirementUpdate(
        for registration: SourceInstallationService.Registration, sourceWide: Bool
    ) -> SQLQueryString {
        sourceWide
            ? """
                UPDATE source_bindings SET revoked_at = CURRENT_TIMESTAMP WHERE id = \(bind: registration.source.id)
                RETURNING revoked_at IS NOT NULL AS retired
                """
            : """
                UPDATE source_installations SET revoked_at = CURRENT_TIMESTAMP
                WHERE participant_id = \(bind: registration.source.participantID) AND registration_id = \(bind: registration.installation.registrationID)
                RETURNING revoked_at IS NOT NULL AS retired
                """
    }

    @Test(arguments: [false, true], [false, true])
    func actualRuntimeCannotRetireCoveredSourceWithoutDecision(sourceWide: Bool, fenced: Bool) async throws {
        try await Self.withRuntime { fixture in
            try await ParticipantFixtures.createParticipant(on: fixture.operatorDatabase)
            let registration = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await RecoverySourceRetirementTests.register(.healthKit, on: fixture.operatorApp)
            }
            let gates = try RecoveryGateTests.Fixture().repository(for: fixture.operatorApp)
            try await gates.transition(.bootstrap)
            try await gates.transition(.activate)
            if fenced { try await gates.transition(.fence) }
            let update = Self.retirementUpdate(for: registration, sourceWide: sourceWide)
            let constraint = sourceWide ? "source_bindings_retirement_commit" : "source_installations_retirement_commit"
            for immediate in [false, true] {
                await #expect {
                    try await RecoveryGateRepository.transaction(on: fixture.database) { _, sql in
                        let rows = try await sql.raw(update).all()
                        try #require(rows.count == 1)
                        try #require(try rows[0].decode(column: "retired", as: Bool.self))
                        if immediate {
                            try await sql.raw("SET CONSTRAINTS \(ident: constraint) IMMEDIATE").run()
                        }
                    }
                } throws: { error in
                    let info = (error as? PSQLError)?.serverInfo
                    return info?[.sqlState] == "23514" && info?[.message] == "Source retirement requires its recovery decision"
                }
                let retained = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                    try await fixture.operatorApp.grove[SourceInstallationService.self].find(registrationID: registration.installation.registrationID)
                }
                #expect(retained == registration)
            }
        }
    }

    @Test
    func runtimeMustNotExecuteSourceRetirementConstraint() async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("GRANT EXECUTE ON FUNCTION public.trove_recovery_source_retirement_commit() TO \(ident: fixture.role)")
                .run()
            await Self.expectRejected(on: fixture.database)
            try await fixture.admin.raw("REVOKE EXECUTE ON FUNCTION public.trove_recovery_source_retirement_commit() FROM \(ident: fixture.role)")
                .run()
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
        }
    }

    @Test(arguments: ["source_bindings", "source_installations"])
    func sourceRetirementConstraintMustBeAlwaysEnabled(table: String) async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            let trigger = table + "_retirement_commit"
            try await fixture.admin.raw("ALTER TABLE public.\(ident: table) DISABLE TRIGGER \(ident: trigger)").run()
            await Self.expectRejected(on: fixture.database)
            try await fixture.admin.raw("ALTER TABLE public.\(ident: table) ENABLE ALWAYS TRIGGER \(ident: trigger)").run()
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
        }
    }
}
