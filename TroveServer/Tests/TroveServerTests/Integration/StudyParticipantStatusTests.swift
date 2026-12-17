// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
import TroveAPIServer
import TroveAPITypes
@testable import TroveServer
import Vapor
import VaporTesting


struct StudyParticipantStatusTests {
    typealias Page = Components.Schemas.StudyParticipantStatusPage

    static let reader = AuthContext(
        issuer: TestApp.researcherIssuer,
        subject: "researcher-test-user",
        email: "coordinator@example.test",
        roles: [TestApp.researcherRole],
        groups: ["/Test Group/researcher", "/Test Group/data-reader"],
        researcherRole: TestApp.researcherRole,
        participantRole: TestApp.participantRole
    )

    static func page(_ study: UUID, bearer: String?, on app: Application, query: String = "") async throws -> Page {
        let response = try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(study)/participants\(query)") { $0.bearerAuth(bearer) }
        try #require(response.status == .ok)
        #expect(response.headers.first(name: .cacheControl) == "no-store")
        return try TaskCompletionFixture.decode(Page.self, from: response)
    }

    static func assertDisclosures(study: UUID, count: Int, on app: Application) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        let rows = try await sql.raw("""
            SELECT actor_issuer, actor_subject, study_id, target_id, outcome
            FROM audit_events WHERE action = 'study.data.disclosure'
            """)
            .all()
        #expect(rows.count == count)
        for row in rows {
            #expect(try row.decode(column: "actor_issuer", as: String.self) == reader.issuer)
            #expect(try row.decode(column: "actor_subject", as: String.self) == reader.subject)
            #expect(try row.decode(column: "study_id", as: UUID.self) == study)
            #expect(try row.decode(column: "target_id", as: UUID.self) == study)
            #expect(try row.decode(column: "outcome", as: String.self) == "disclosure_intent")
        }
    }

    private static func waitForBlockedSession(on sql: any SQLDatabase) async throws {
        for _ in 0..<150 {
            let row = try await sql.raw("""
                SELECT EXISTS (
                    SELECT 1 FROM pg_locks waiter WHERE NOT waiter.granted
                        AND pg_backend_pid() = ANY(pg_blocking_pids(waiter.pid))
                ) AS blocked
                """)
                .first()
            if try row?.decode(column: "blocked", as: Bool.self) == true {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Status did not wait for the held enrollment row")
        throw TroveServer.ServerError.unexpectedError
    }

    @Test
    func requiresDataReaderAndRejectsForeignCursorWithoutDisclosing() async throws {
        try await TestApp.withApp(token: StudyDataFixture.reader) { app, reader in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app, consentCount: 1)
            let researcher = try await TaskCompletionFixture.token(
                subject: "researcher-test-user", roles: [TestApp.researcherRole], groups: ["/Test Group/researcher"]
            )
            let base = "\(apiBasePath)/studies/\(fixture.studyIDs[0])/participants"
            let restricted = try await app.sendRequest(.GET, base) { $0.bearerAuth(researcher) }
            #expect(restricted.status == .forbidden)
            let participant = try await TaskCompletionFixture.token()
            let foreignRole = try await app.sendRequest(.GET, base) { $0.bearerAuth(participant) }
            #expect(foreignRole.status == .forbidden)
            let foreign = try await app.sendRequest(.GET, "\(base)?after=\(fixture.enrollmentIDs[1])") { $0.bearerAuth(reader) }
            #expect(foreign.status == .badRequest)
            let oversized = try await app.sendRequest(.GET, "\(base)?limit=26") { $0.bearerAuth(reader) }
            #expect(oversized.status == .badRequest)
            #expect(try await StudyDataFixture.disclosureCount(on: app.db) == 0)

            try await StudyDataFixture.rejectAudit(on: app.db)
            let blocked = try await app.sendRequest(.GET, base) { $0.bearerAuth(reader) }
            #expect(blocked.status == .internalServerError)
            #expect(!blocked.body.string.contains("items"))
            #expect(!blocked.body.string.lowercased().contains(fixture.enrollmentIDs[0].uuidString.lowercased()))
        }
    }

    @Test
    func continuationKeepsExactAdoptionWhenALaterRevisionIsPublished() async throws {
        try await TestApp.withApp(token: StudyDataFixture.reader) { app, reader in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let study = fixture.studyIDs[0]
            let later = try await PublishedStudyFixtures.createNextClinicalRevision(on: app.db, studyId: study)
            let second = try await ParticipantFixtures.createParticipant(on: app.db, identityProviderId: "second-status-participant")
            let secondID = try second.requireID()
            let pending = Enrollment(participantId: secondID, studyId: study, currentRevision: later.revision)
            try await pending.create(on: app.db)
            let pendingID = try pending.requireID()
            let first = try await Self.page(study, bearer: reader, on: app, query: "?limit=1")
            let cursor = try #require(first.nextAfter)
            #expect(first.items.count == 1 && first.items.first?.enrollmentId == cursor)
            let last = try await Self.page(study, bearer: reader, on: app, query: "?limit=1&after=\(cursor)")
            #expect(last.items.count == 1 && last.nextAfter == nil)
            let all = first.items + last.items
            let accepted = try #require(all.first { UUID(uuidString: $0.enrollmentId) == fixture.enrollmentIDs[0] })
            let awaiting = try #require(all.first { UUID(uuidString: $0.enrollmentId) == pendingID })
            #expect(accepted.currentRevision == 1 && accepted.latestPublishedRevision == later.revision)
            #expect(accepted.consent?.consentId == fixture.consentIDs[0].uuidString.lowercased())
            #expect(awaiting.state == .awaitingConsent && awaiting.consent == nil && awaiting.tasks == nil && awaiting.collection == nil)
            try await Self.assertDisclosures(study: study, count: 2, on: app)
        }
    }

    /// One stored event granted to one study is visible in that study's status only, and no internal identifier leaks.
    @Test
    func overlappingStudiesSeeOnlyTheirOwnGrantsAndWithdrawalHidesDetails() async throws {
        try await TestApp.withApp(token: StudyDataFixture.reader) { app, reader in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let event = try ClinicalEventStoreTests.event(source: fixture.source)
            try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                _ = try await ClinicalEventStore(database: app.db).accept(
                    event, sourceID: fixture.source.id, targets: fixture.targets(for: event, studies: [0]), installation: fixture.installation
                )
            }
            let refusal = CollectionOmissionTests.omission(source: fixture.source, consents: [fixture.consentIDs[0]])
            try #require(try await CollectionOmissionTests.submit([refusal], fixture: fixture, on: app).first?.receipt != nil)
            for index in 0..<2 {
                let response = try await app.sendRequest(.GET, "\(apiBasePath)/studies/\(fixture.studyIDs[index])/participants") {
                    $0.bearerAuth(reader)
                }
                try #require(response.status == .ok)
                let page = try TaskCompletionFixture.decode(Page.self, from: response)
                let item = try #require(page.items.first)
                let window = try #require(item.collection?.first)
                #expect(page.items.count == 1 && page.nextAfter == nil)
                #expect(UUID(uuidString: item.enrollmentId) == fixture.enrollmentIDs[index])
                #expect(item.state == .active && item.consent?.consentId == fixture.consentIDs[index].uuidString.lowercased())
                #expect(window.state == (index == 0 ? .delivered : .noDataYet) && (window.lastDeliveryAt != nil) == (index == 0))
                #expect(window.acceptedThrough == nil && window.refusedRecords == (index == 0 ? 1 : 0) && window.requirement == .required)
                let body = response.body.string.lowercased()
                for identifier in [fixture.source.id, fixture.enrollmentIDs[1 - index], fixture.consentIDs[1 - index]] {
                    #expect(!body.contains(identifier.uuidString.lowercased()))
                }
            }
            _ = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: fixture.enrollmentIDs[0])
            }
            let withdrawn = try #require(try await Self.page(fixture.studyIDs[0], bearer: reader, on: app).items.first)
            #expect(withdrawn.state == .withdrawn)
            #expect(withdrawn.consent == nil && withdrawn.tasks == nil && withdrawn.collection == nil)
        }
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Row locks require the isolated PostgreSQL store"))
    func statusWaitsForEnrollmentWithoutHoldingTheStudyLock() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await ClinicalEventStoreTests.prepare(on: app)
            let study = fixture.studyIDs[0]
            let status = try await app.db.transaction { transaction in
                _ = try await ConsentRepository(database: transaction).lockEnrollment(id: fixture.enrollmentIDs[0], on: transaction)
                let sql = try #require(transaction as? any SQLDatabase)
                try await sql.raw("SET LOCAL lock_timeout = '1000ms'").run()
                let pending = Task {
                    try await AuthContext.$current.withValue(Self.reader) {
                        try await app.grove[StudyService.self].participantStatusPage(studyID: study, after: nil, limit: 1)
                    }
                }
                do {
                    try await Self.waitForBlockedSession(on: sql)
                    _ = try await StudyRepository(database: transaction).lockStudy(id: study, on: transaction)
                    return pending
                } catch {
                    pending.cancel()
                    throw error
                }
            }
            #expect(try await status.value.items.first?.tasks?.watermark == 0)
            try await Self.assertDisclosures(study: study, count: 1, on: app)
        }
    }
}
