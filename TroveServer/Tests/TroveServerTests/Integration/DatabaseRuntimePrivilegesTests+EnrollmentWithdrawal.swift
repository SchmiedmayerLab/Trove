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


extension DatabaseRuntimePrivilegesTests {
    static func grantEnrollments(role: String, on sql: any SQLDatabase) async throws {
        try await sql.raw("GRANT SELECT, INSERT ON public.enrollments TO \(ident: role)").run()
        try await sql.raw("""
            GRANT UPDATE (current_revision, state_version, ends_at, withdrawn_at, updated_at, task_closure_base)
            ON public.enrollments TO \(ident: role)
            """)
            .run()
    }

    @Test
    func runtimeCanWithdrawButCannotClearOrRemoveAnEnrollment() async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            let (withdrawn, active) = try await makeEnrollments(on: fixture.database)
            let id = try withdrawn.requireId()
            let sql = try #require(fixture.database as? any SQLDatabase)
            try await sql.raw("""
                UPDATE enrollments SET current_revision = 2, state_version = state_version + 1, task_closure_base = 1
                WHERE id = \(bind: id)
                """)
                .run()
            await expectTerminalFailure("UPDATE enrollments SET withdrawn_at = NULL WHERE id = \(bind: id)", on: sql)
            for statement: SQLQueryString in [
                "DELETE FROM enrollments WHERE id = \(bind: id)", "TRUNCATE enrollments",
                "UPDATE enrollments SET id = \(bind: UUID()) WHERE id = \(bind: id)",
                "UPDATE enrollments SET participant_id = \(bind: active.$participant.id) WHERE id = \(bind: id)",
                "UPDATE enrollments SET study_id = \(bind: active.$study.id) WHERE id = \(bind: id)"
            ] {
                await #expect {
                    try await sql.raw(statement).run()
                } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            }
            let retained = try #require(try await Enrollment.find(id, on: fixture.database))
            #expect(retained.withdrawnAt == withdrawn.withdrawnAt)
            #expect(retained.stateVersion == 4)
        }
    }

    @Test
    func runtimeStartupRequiresTheAlwaysEnabledWithdrawalGuard() async throws {
        try await Self.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            for mode in ["DISABLE", "ENABLE", "ENABLE REPLICA"] {
                try await fixture.admin.raw("""
                    ALTER TABLE public.enrollments \(unsafeRaw: mode) TRIGGER enrollment_withdrawal_is_terminal
                    """)
                    .run()
                await Self.expectRejected(on: fixture.database)
            }
            try await fixture.admin.raw("ALTER TABLE public.enrollments ENABLE ALWAYS TRIGGER enrollment_withdrawal_is_terminal").run()
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("DROP TRIGGER enrollment_withdrawal_is_terminal ON public.enrollments").run()
            await Self.expectRejected(on: fixture.database)
        }
    }

    @Test(arguments: [
        "UPDATE", "UPDATE (id)", "UPDATE (participant_id)", "UPDATE (study_id)", "DELETE", "TRUNCATE", "TRIGGER"
    ])
    func runtimeStartupRejectsExcessiveEnrollmentGrants(privilege: String) async throws {
        try await Self.withRuntime { fixture in
            try await fixture.admin.raw("GRANT \(unsafeRaw: privilege) ON public.enrollments TO \(ident: fixture.role)").run()
            await Self.expectRejected(on: fixture.database)
        }
    }
}


extension EnrollmentSchemaTests {
    @Test
    func withdrawnEnrollmentIsRetainedDuringAdministrativeChanges() async throws {
        try await TestApp.withApp { app, _ in
            let (withdrawn, active) = try await makeEnrollments(on: app.db, withInvitation: false)
            let id = try withdrawn.requireId()
            let sql = try #require(app.db as? any SQLDatabase)
            for statement: SQLQueryString in [
                "DELETE FROM enrollments WHERE id = \(bind: id)",
                "UPDATE enrollments SET id = \(bind: UUID()) WHERE id = \(bind: id)",
                "UPDATE enrollments SET participant_id = \(bind: active.$participant.id) WHERE id = \(bind: id)",
                "UPDATE enrollments SET study_id = \(bind: active.$study.id) WHERE id = \(bind: id)",
                "UPDATE enrollments SET withdrawn_at = NULL, state_version = 4 WHERE id = \(bind: id)"
            ] {
                await expectTerminalFailure(statement, on: sql)
            }
            try await active.delete(on: app.db)
            let retained = try #require(try await Enrollment.find(id, on: app.db))
            #expect(retained.withdrawnAt == withdrawn.withdrawnAt)
            #expect(retained.$participant.id == withdrawn.$participant.id)
            #expect(retained.$study.id == withdrawn.$study.id)
            #expect(retained.stateVersion == 3)
            #expect(try await Enrollment.query(on: app.db).count() == 1)
        }
    }

    @Test
    func sqliteReplacementCannotRemoveAWithdrawnEnrollment() async throws {
        try await TestApp.withApp { app, _ in
            try await app.db.withConnection { database in
                try await verifySQLiteReplacement(on: database)
            }
        }
    }
}


private func verifySQLiteReplacement(on database: any Database) async throws {
    let sql = try #require(database as? any SQLDatabase)
    guard sql.dialect.name == "sqlite" else {
        return
    }
    try await sql.raw("PRAGMA recursive_triggers = OFF").run()
    let (withdrawn, active) = try await makeEnrollments(on: database)
    let id = try withdrawn.requireId()
    let activeID = try active.requireId()
    let table = try #require(try await sql.raw("PRAGMA table_list('enrollments')").first())
    #expect(try table.decode(column: "wr", as: Int.self) == 1)
    for statement: SQLQueryString in [
        """
        INSERT OR REPLACE INTO enrollments (id, participant_id, study_id, current_revision, participation_data, created_at)
        VALUES (\(bind: id), \(bind: active.$participant.id), \(bind: active.$study.id), 1, '{}', 0)
        """,
        """
        REPLACE INTO enrollments (id, participant_id, study_id, current_revision, participation_data, created_at)
        VALUES (\(bind: UUID()), \(bind: withdrawn.$participant.id), \(bind: withdrawn.$study.id), 1, '{}', 0)
        """,
        """
        INSERT OR REPLACE INTO enrollments (
            id, participant_id, study_id, invitation_code_id, current_revision, participation_data, created_at
        )
        VALUES (\(bind: UUID()), \(bind: active.$participant.id), \(bind: withdrawn.$study.id),
            \(bind: withdrawn.$invitationCode.id), 1, '{}', 0)
        """,
        "UPDATE OR REPLACE enrollments SET id = \(bind: id) WHERE id = \(bind: activeID)",
        """
        UPDATE OR REPLACE enrollments SET participant_id = \(bind: withdrawn.$participant.id), study_id = \(bind: withdrawn.$study.id)
        WHERE id = \(bind: activeID)
        """,
        """
        UPDATE OR REPLACE enrollments SET study_id = \(bind: withdrawn.$study.id), invitation_code_id = \(bind: withdrawn.$invitationCode.id)
        WHERE id = \(bind: activeID)
        """
    ] {
        await expectTerminalFailure(statement, on: sql)
    }
    #expect(try await Enrollment.find(id, on: database)?.withdrawnAt == withdrawn.withdrawnAt)
    let retainedActive = try #require(try await Enrollment.find(activeID, on: database))
    #expect(retainedActive.withdrawnAt == nil)
    #expect(try await Enrollment.query(on: database).count() == 2)
    try await verifySQLiteUnrelatedWrites(withdrawn: withdrawn, active: active, on: database, sql: sql)
}


private func verifySQLiteUnrelatedWrites(
    withdrawn: Enrollment,
    active: Enrollment,
    on database: any Database,
    sql: any SQLDatabase
) async throws {
    let unrelated = Enrollment(participantId: active.$participant.id, studyId: withdrawn.$study.id, currentRevision: 1)
    try await unrelated.save(on: database)
    let unrelatedID = try unrelated.requireId()
    #expect(try await Enrollment.find(unrelatedID, on: database)?.currentRevision == 1)
    let replacementID = UUID()
    try await sql.raw("""
        INSERT OR REPLACE INTO enrollments (id, participant_id, study_id, current_revision, participation_data, created_at)
        VALUES (\(bind: replacementID), \(bind: unrelated.$participant.id), \(bind: unrelated.$study.id), 2, '{}', 0)
        """)
        .run()
    #expect(try await Enrollment.find(unrelatedID, on: database) == nil)
    #expect(try await Enrollment.find(replacementID, on: database)?.currentRevision == 2)
    #expect(try await Enrollment.find(withdrawn.requireId(), on: database)?.withdrawnAt == withdrawn.withdrawnAt)
    #expect(try await Enrollment.query(on: database).count() == 3)
}

private func makeEnrollments(
    on database: any Database, withInvitation: Bool = true
) async throws -> (withdrawn: Enrollment, active: Enrollment) {
    let group = try await GroupFixtures.createGroup(on: database)
    let study = try await StudyFixtures.createStudy(on: database, groupId: group.requireId(), title: "Withdrawal")
    let otherStudy = try await StudyFixtures.createStudy(on: database, groupId: group.requireId(), title: "Other")
    let participant = try await ParticipantFixtures.createParticipant(on: database)
    let otherParticipant = try await ParticipantFixtures.createParticipant(on: database, identityProviderId: "other-participant")
    let invitationID: UUID?
    if withInvitation {
        let invitation = InvitationCode(studyId: try study.requireId(), code: "withdrawal-test")
        try await invitation.save(on: database)
        invitationID = try invitation.requireId()
    } else {
        invitationID = nil
    }
    let enrollment = Enrollment(
        participantId: try participant.requireId(),
        studyId: try study.requireId(),
        currentRevision: 1,
        invitationCodeId: invitationID
    )
    try await enrollment.save(on: database)
    let stored = try #require(try await Enrollment.find(enrollment.requireID(), on: database))
    stored.endsAt = Date(timeIntervalSince1970: 1_800_000_001)
    stored.stateVersion = 2
    try await stored.save(on: database)
    stored.withdrawnAt = Date(timeIntervalSince1970: 1_800_000_000)
    stored.stateVersion = 3
    try await stored.save(on: database)
    let active = Enrollment(participantId: try otherParticipant.requireId(), studyId: try otherStudy.requireId(), currentRevision: 1)
    try await active.save(on: database)
    return (stored, active)
}


private func expectTerminalFailure(_ statement: SQLQueryString, on sql: any SQLDatabase) async {
    await #expect {
        try await sql.raw(statement).run()
    } throws: { error in
        if sql.dialect.name == "postgresql" {
            return (error as? PSQLError)?.serverInfo?[.sqlState] == "23514"
        }
        return (error as? any DatabaseError)?.isConstraintFailure == true
            && String(describing: error).contains("Enrollment withdrawal is irreversible")
    }
}
