// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


struct StudyExportCaptureOwnerTests {
    private static func createStudy(on database: any Database) async throws -> UUID {
        let group = try await GroupFixtures.createGroup(on: database, name: "Capture owners")
        let study = try await StudyFixtures.createStudy(on: database, groupId: group.requireId())
        return try study.requireId()
    }

    private static func enroll(
        _ participant: UUID, as id: UUID, in study: UUID, on database: any Database, end: Date? = nil
    ) async throws {
        try await ParticipantFixtures.createParticipant(on: database, identityProviderId: participant.uuidString, id: participant)
        let enrollment = Enrollment(participantId: participant, studyId: study, currentRevision: 1, id: id)
        enrollment.endsAt = end
        try await enrollment.create(on: database)
    }

    private static func captureAfterRejectedReactivation(
        _ header: ExportMembership.Header, scope: ExportScope, enrollment: UUID, fixture: DatabaseRuntimePrivilegesTests.RuntimeFixture
    ) async throws {
        let studyID = header.studyID
        try await fixture.database.transaction { database in
            let sql = try #require(database as? any SQLDatabase)
            try await sql.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
            let query = StudyDataQuery(database: database)
            let owners = try await query.lockCaptureOwners(studyID: studyID, scope: scope)
            try await StudyRepository(database: database).lockStudy(id: studyID, on: database)
            try await query.verifyCaptureOwners(owners, studyID: studyID, scope: scope)

            await #expect {
                try await fixture.database.transaction { other in
                    let outside = try #require(other as? any SQLDatabase)
                    try await outside.raw("SET LOCAL lock_timeout = '2s'").run()
                    try await outside.raw("UPDATE enrollments SET withdrawn_at = NULL WHERE id = \(bind: enrollment)").run()
                }
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "23514" }

            let page = try await StudyOmissionQuery(database: database).page(studyID: studyID, before: nil, limit: 1)
            #expect(page.total == 0 && page.counts.isEmpty && page.omissions.isEmpty)
            var writer = try await StudyExportCaptureStore(sql: sql).begin(header)
            try #require(writer.omissionWatermark == 1)
            try await fixture.operatorApp.grove[StudyService.self].captureOmissionEvidence(scope: scope, owners: owners, sql: sql, writer: &writer)
            try await writer.seal(request: UUID())
        }
    }

    private static func expectEnrollmentLocked(_ enrollment: UUID, on database: any Database) async throws {
        let sql = try #require(database as? any SQLDatabase)
        await #expect {
            try await sql.raw("SELECT id FROM enrollments WHERE id = \(bind: enrollment) FOR UPDATE NOWAIT").run()
        } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "55P03" }
    }

    @Test
    func resolvesEnrollmentEndsAcrossOwnerPages() async throws {
        try await TestApp.withApp { app, _ in
            let studyID = try await Self.createStudy(on: app.db)
            let end = Date(timeIntervalSince1970: 2_000_000_000.125)
            let owners = try await app.db.transaction { database in
                var owners: [(enrollment: UUID, participant: UUID)] = []
                for index in 0..<130 {
                    let participant = try #require(UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", 130 - index)))
                    let enrollment = try #require(UUID(uuidString: String(format: "10000000-0000-0000-0000-%012d", index)))
                    try await Self.enroll(participant, as: enrollment, in: studyID, on: database, end: index.isMultiple(of: 2) ? end : nil)
                    owners.append((enrollment, participant))
                }
                return owners
            }
            try await app.db.transaction { database in
                let query = StudyDataQuery(database: database)
                let scope = try ExportScope(nil)
                let locked = try await query.lockCaptureOwners(studyID: studyID, scope: scope)
                try await StudyRepository(database: database).lockStudy(id: studyID, on: database)
                try await query.verifyCaptureOwners(locked, studyID: studyID, scope: scope)

                let lastPage = Array(owners.suffix(2))
                let snapshots = try await locked.snapshots(for: lastPage)
                #expect(snapshots.count == 2)
                #expect(snapshots[lastPage[0].enrollment]?.endsAt == end)
                #expect(snapshots[lastPage[1].enrollment]?.endsAt == nil)
                await #expect {
                    try await locked.snapshots(for: [(lastPage[0].enrollment, lastPage[1].participant)])
                } throws: { ($0 as? ServerError)?.status == .conflict }
            }
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil))
    func rejectsOwnerInsertedBeforeStudyLock() async throws {
        try await TestApp.withApp { app, _ in
            let studyID = try await Self.createStudy(on: app.db)
            let participant = UUID(), enrollment = UUID()
            try await Self.enroll(participant, as: enrollment, in: studyID, on: app.db)
            await #expect {
                try await app.db.transaction { database in
                    let query = StudyDataQuery(database: database)
                    let scope = try ExportScope(nil)
                    let locked = try await query.lockCaptureOwners(studyID: studyID, scope: scope)
                    try await Self.expectEnrollmentLocked(enrollment, on: app.db)
                    try await Self.enroll(UUID(), as: UUID(), in: studyID, on: app.db)
                    try await StudyRepository(database: database).lockStudy(id: studyID, on: database)
                    try await query.verifyCaptureOwners(locked, studyID: studyID, scope: scope)
                }
            } throws: { ($0 as? ServerError)?.status == .conflict }
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil))
    func runtimeRequiresTheEnabledTerminalWithdrawalGuard() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            try await fixture.admin.raw("""
                ALTER TABLE public.enrollments DISABLE TRIGGER enrollment_withdrawal_is_terminal
                """)
                .run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database)
            try await fixture.admin.raw("""
                ALTER TABLE public.enrollments ENABLE ALWAYS TRIGGER enrollment_withdrawal_is_terminal
                """)
                .run()
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil))
    func runtimeCannotReactivateWithdrawnOwnerAfterCaptureVerification() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            let app = fixture.operatorApp
            let admitted = try await ClinicalEventStoreTests.prepare(on: app)
            let studyID = admitted.studyIDs[0]
            let enrollmentID = admitted.enrollmentIDs[0]
            let omission = CollectionOmissionTests.omission(source: admitted.source, consents: [admitted.consentIDs[0]])
            let results = try await CollectionOmissionTests.submit([omission], fixture: admitted, on: app)
            try #require(results.first?.receipt != nil)
            let withdrawn = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: enrollmentID)
            }
            try #require(withdrawn.withdrawnAt != nil)

            let scope = try ExportScope(nil)
            let header = ExportMembership.Header(
                studyID: studyID,
                id: UUID(),
                projectionSeed: UUID(),
                capturedAt: try TaskOccurrenceStore.microseconds(Date()),
                versions: .current,
                scope: scope.value
            )
            try await Self.captureAfterRejectedReactivation(header, scope: scope, enrollment: enrollmentID, fixture: fixture)
            let sql = try #require(fixture.database as? any SQLDatabase)
            let result = try await sql.raw("""
                SELECT omission_evidence_rows FROM study_export_jobs WHERE id = \(bind: header.id)
                """)
                .first()
            let sealed = try #require(result)
            #expect(try sealed.decode(column: "omission_evidence_rows", as: Int64.self) == 0)
        }
    }

    @Test
    func rejectsExplicitWithdrawnSubject() async throws {
        try await TestApp.withApp { app, _ in
            let studyID = try await Self.createStudy(on: app.db)
            let enrollment = UUID()
            try await Self.enroll(UUID(), as: enrollment, in: studyID, on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            let withdrawnAt = Date(timeIntervalSince1970: 2_000_000_000.125)
            try await sql.raw("UPDATE enrollments SET withdrawn_at = \(bind: withdrawnAt) WHERE id = \(bind: enrollment)").run()
            await #expect(throws: (any Error).self) {
                try await sql.raw("UPDATE enrollments SET withdrawn_at = NULL WHERE id = \(bind: enrollment)").run()
            }
            let retained = try #require(try await Enrollment.find(enrollment, on: app.db))
            #expect(retained.withdrawnAt == withdrawnAt)
            var selection = ExportScope.full
            selection.subjectIds = [enrollment.uuidString]
            let scope = try ExportScope(selection)
            await #expect {
                try await app.db.transaction { database in
                    _ = try await StudyDataQuery(database: database).lockCaptureOwners(studyID: studyID, scope: scope)
                }
            } throws: { ($0 as? ServerError)?.status == .badRequest }
        }
    }
}
