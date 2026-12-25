// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


private actor ExportAuthorityFixture {
    private var remainingChecks: Int?
    private var hasResearcherRole = true
    private var unavailable: ServerError?

    func allowChecks(_ count: Int) {
        remainingChecks = count
    }

    func restore() {
        remainingChecks = nil
        unavailable = nil
    }

    func dropResearcherRole() {
        hasResearcherRole = false
    }

    func makeUnavailable(
        _ error: ServerError = .init(status: .serviceUnavailable, title: "Authorization Unavailable", detail: "Try again later")
    ) {
        unavailable = error
    }

    func authority(for actor: AuditActor, groups: [String]) throws -> GrantorAuthority {
        if let unavailable { throw unavailable }
        let enabled = remainingChecks.map { $0 > 0 } ?? true
        if let count = remainingChecks {
            remainingChecks = max(0, count - 1)
        }
        let roles = hasResearcherRole ? [TestApp.researcherRole] : []
        return .init(issuer: actor.issuer, subject: actor.subject, enabled: enabled, roles: roles, groups: groups)
    }
}


struct StudyExportDispatchTests {
    private static let groups = ["/Test Group/researcher", "/Test Group/data-reader", "/Test Group/principal-investigator"]

    private static func identity() throws -> StudyExportWorkerLoop.Identity {
        try .init(
            researcherRole: TestApp.researcherRole,
            participantRole: TestApp.participantRole,
            clientPolicy: .production,
            auditConfiguration: AuditConfiguration(applicationRevision: nil)
        )
    }

    private static func worker(_ app: Application) throws -> StudyExportWorkerLoop {
        try .init(studies: app.grove[StudyService.self], identity: identity())
    }

    private static func submit(_ path: String, app: Application, token: String?) async throws -> Components.Schemas.FrozenExport {
        let response = try await app.sendRequest(.POST, path + "/execution") { $0.bearerAuth(token) }
        try #require(response.status == .ok)
        return try FrozenStudyExportTests.manifest(response)
    }

    private static func status(_ path: String, app: Application, token: String?) async throws -> Components.Schemas.FrozenExport {
        let response = try await app.sendRequest(.GET, path) { $0.bearerAuth(token) }
        try #require(response.status == .ok)
        return try FrozenStudyExportTests.manifest(response)
    }

    private static func create(app: Application, token: String?) async throws -> (id: UUID, path: String) {
        let fixture = try await ClinicalEventStoreTests.prepare(on: app)
        _ = try await StudyDataFixture.accept(fixture, on: app)
        let studyID = fixture.studyIDs[0]
        let response = try await FrozenStudyExportTests.create(study: studyID, request: UUID(), app: app, bearer: token)
        try #require(response.status == .ok)
        let captured = try FrozenStudyExportTests.manifest(response)
        #expect(captured.status == .queued && captured.preparation == .awaiting)
        let id = try captured.id.requireId()
        return (id, "\(apiBasePath)/studies/\(studyID)/exports/\(captured.id)")
    }

    private static func disclosures(on sql: any SQLDatabase) async throws -> Int {
        try await sql.raw("SELECT id FROM audit_events WHERE action = 'study.export.disclosure'").all().count
    }

    private static func expectUnpublished(on sql: any SQLDatabase) async throws {
        #expect(try await sql.raw("SELECT id FROM study_export_files").all().isEmpty)
        #expect(try await sql.raw("SELECT ordinal FROM study_export_file_members").all().isEmpty)
        #expect(try await sql.raw("SELECT job_id FROM study_export_index_builds").all().isEmpty)
        #expect(try await sql.raw("SELECT id FROM audit_events WHERE action = 'study.export.executed'").all().isEmpty)
        let execution = try #require(try await sql.raw("SELECT attempt_id FROM study_export_executions").first())
        #expect(try execution.decode(column: "attempt_id", as: UUID?.self) == nil)
    }

    @Test
    func backgroundRequestPersistsBeforeWorkerAndPublishesDownload() async throws {
        let authority = ExportAuthorityFixture()
        try await TestApp.withApp(
            token: .researcher(groups: Self.groups),
            grantorAuthority: .init { actor in try await authority.authority(for: actor, groups: Self.groups) }
        ) { app, token in
            let job = try await Self.create(app: app, token: token)
            #expect(try await Self.submit(job.path, app: app, token: token).preparation == .queued)
            #expect(try await Self.submit(job.path, app: app, token: token).preparation == .queued)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT job_id FROM study_export_dispatch").all().count == 1)
            #expect(try await sql.raw("SELECT id FROM study_export_files").all().isEmpty)
            let requested = try await sql.raw("""
                SELECT actor_issuer, executing_client_id, application_revision FROM audit_events
                WHERE action = 'study.export.preparation.requested'
                """)
                .all()
            #expect(requested.count == 1)
            let audit = try #require(requested.first)
            #expect(try audit.decode(column: "actor_issuer", as: String.self) == TestApp.issuer)
            #expect(try audit.decode(column: "executing_client_id", as: String.self) == "trove-web")
            #expect(try audit.decode(column: "application_revision", as: String.self) == "test-revision")

            // A newly created worker sees the stored scheduling request. It publishes without disclosing.
            let disclosures = try await Self.disclosures(on: sql)
            try await Self.worker(app).tick()
            #expect(try await Self.disclosures(on: sql) == disclosures)
            let ready = try await Self.status(job.path, app: app, token: token)
            #expect(ready.status == .ready && ready.preparation == nil)
            let download = try await app.sendRequest(.GET, job.path + "/download") { $0.bearerAuth(token) }
            try #require(download.status == .ok)
            let bytes = Data(download.body.readableBytesView)
            #expect(bytes.count == ready.byteCount)
            #expect(FHIRValidationClient.digest(bytes) == ready.sha256)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE action = 'study.export.executed'").all().count == 1)
        }
    }

    @Test
    func rechecksCurrentIdentityBeforePublicationAndAllowsAuthorizedRetry() async throws {
        let authority = ExportAuthorityFixture()
        try await TestApp.withApp(
            token: .researcher(groups: Self.groups),
            grantorAuthority: .init { actor in try await authority.authority(for: actor, groups: Self.groups) }
        ) { app, token in
            let job = try await Self.create(app: app, token: token)
            #expect(try await Self.submit(job.path, app: app, token: token).preparation == .queued)
            let sql = try #require(app.db as? any SQLDatabase)
            let dispatch = StudyExportDispatch(sql: sql)
            let previous = try #require(try await dispatch.next())
            let worker = try Self.worker(app)
            // The worker can resolve the requester once, then loses authority before publication.
            await authority.allowChecks(1)
            try await worker.tick()
            #expect(try await dispatch.preparation(for: job.id) == .blocked)
            #expect(try await sql.raw("SELECT id FROM study_export_files").all().isEmpty)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE action = 'study.export.executed'").all().isEmpty)
            #expect(try await sql.raw("SELECT ordinal FROM study_export_file_members").all().isEmpty)
            #expect(try await sql.raw("SELECT job_id FROM study_export_index_builds").all().isEmpty)

            let disclosures = try await Self.disclosures(on: sql)
            let denied = try await app.sendRequest(.POST, job.path + "/execution") { $0.bearerAuth(token) }
            #expect(denied.status == .forbidden)
            #expect(try await Self.disclosures(on: sql) == disclosures)
            let blocked = try #require(try await sql.raw("SELECT denied, dispatch_version FROM study_export_dispatch").first())
            #expect(try blocked.decode(column: "denied", as: Bool.self))
            #expect(try blocked.decode(column: "dispatch_version", as: Int64.self) == previous.version + 1)

            await authority.restore()
            #expect(try await Self.submit(job.path, app: app, token: token).preparation == .queued)
            let staleCanClaim = try await app.db.transaction { database in
                let transaction = try #require(database as? any SQLDatabase)
                return try await StudyExportDispatch(sql: transaction).lockEligible(previous)
            }
            #expect(!staleCanClaim)
            try await StudyExportDispatch.recordFailure(previous, denied: true, on: app.db)
            #expect(try await Self.status(job.path, app: app, token: token).preparation == .queued)
            try await worker.tick()
            #expect(try await Self.status(job.path, app: app, token: token).status == .ready)
        }
    }

    @Test
    func foregroundExecutionChecksLiveAuthorityAndAuditsItsResponse() async throws {
        let authority = ExportAuthorityFixture()
        try await TestApp.withApp(
            token: .researcher(groups: Self.groups),
            grantorAuthority: .init { actor in try await authority.authority(for: actor, groups: Self.groups) }
        ) { app, token in
            let job = try await Self.create(app: app, token: token)
            let sql = try #require(app.db as? any SQLDatabase)
            let disclosures = try await Self.disclosures(on: sql)
            let path = job.path + "/execution?background=false"
            await authority.allowChecks(0)
            let denied = try await app.sendRequest(.POST, path) { $0.bearerAuth(token) }
            #expect(denied.status == .forbidden)
            try await Self.expectUnpublished(on: sql)
            #expect(try await Self.disclosures(on: sql) == disclosures)

            await authority.restore()
            let ready = try await app.sendRequest(.POST, path) { $0.bearerAuth(token) }
            try #require(ready.status == .ok)
            #expect(try FrozenStudyExportTests.manifest(ready).status == .ready)
            #expect(try await Self.disclosures(on: sql) == disclosures + 1)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE action = 'study.export.executed'").all().count == 1)
        }
    }

    @Test
    func unavailableIdentityDefersRetryWithoutBlockingRequester() async throws {
        let authority = ExportAuthorityFixture()
        try await TestApp.withApp(
            token: .researcher(groups: Self.groups),
            grantorAuthority: .init { actor in try await authority.authority(for: actor, groups: Self.groups) }
        ) { app, token in
            let job = try await Self.create(app: app, token: token)
            #expect(try await Self.submit(job.path, app: app, token: token).preparation == .queued)
            await authority.makeUnavailable()
            let sql = try #require(app.db as? any SQLDatabase)
            // Even after many failures, an unavailable identity provider keeps the shortest wait.
            try await sql.raw("UPDATE study_export_dispatch SET dispatch_version = 8").run()
            let worker = try Self.worker(app)
            await #expect(throws: ServerError.self) {
                try await worker.tick()
            }
            let dispatch = StudyExportDispatch(sql: sql)
            #expect(try await dispatch.next() == nil)
            #expect(try await dispatch.next(now: Date().addingTimeInterval(60))?.jobID == job.id)
            await authority.restore()
            #expect(try await Self.status(job.path, app: app, token: token).preparation == .queued)
            try await Self.expectUnpublished(on: sql)
        }
    }

    @Test(arguments: [false, true])
    func staleTokenCannotSubmitOrDiscloseReadyExecution(alreadyReady: Bool) async throws {
        let authority = ExportAuthorityFixture()
        try await TestApp.withApp(
            token: .researcher(groups: Self.groups),
            grantorAuthority: .init { actor in try await authority.authority(for: actor, groups: Self.groups) }
        ) { app, token in
            let job = try await Self.create(app: app, token: token)
            let sql = try #require(app.db as? any SQLDatabase)
            let path = job.path + "/execution"
            let foreground = path + "?background=false"
            if alreadyReady {
                let ready = try await app.sendRequest(.POST, foreground) { $0.bearerAuth(token) }
                try #require(ready.status == .ok)
                #expect(try FrozenStudyExportTests.manifest(ready).status == .ready)
            }

            await authority.dropResearcherRole()
            let disclosures = try await Self.disclosures(on: sql)
            for endpoint in alreadyReady ? [path, foreground] : [path] {
                let response = try await app.sendRequest(.POST, endpoint) { $0.bearerAuth(token) }
                #expect(response.status == .forbidden)
            }
            #expect(try await Self.disclosures(on: sql) == disclosures)
            #expect(try await sql.raw("SELECT job_id FROM study_export_dispatch").all().isEmpty)
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE action = 'study.export.preparation.requested'").all().isEmpty)
            #expect(try await sql.raw("SELECT id FROM study_export_files").all().count == (alreadyReady ? 1 : 0))
        }
    }

    @Test(arguments: [false, true])
    func foregroundLeaseOverridesMissingOrBlockedDispatch(blocked: Bool) async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: FrozenStudyExportTests.live) { app, token in
            let job = try await Self.create(app: app, token: token)
            let sql = try #require(app.db as? any SQLDatabase)
            let initial: Components.Schemas.FrozenExportPreparation = blocked ? .blocked : .awaiting
            if blocked {
                try await StudyExportDispatchDatabaseTests.insert(job.id, on: sql, scheduled: .now)
                let candidate = try #require(try await StudyExportDispatch(sql: sql).next())
                try await StudyExportDispatch.recordFailure(candidate, denied: true, on: app.db)
                #expect(try await Self.status(job.path, app: app, token: token).preparation == initial)
            }

            let execution = StudyExportExecution(sql: sql)
            let lease = try #require(try await execution.claim(job.id))
            #expect(try await Self.status(job.path, app: app, token: token).preparation == .preparing)
            try await execution.release(lease)
            #expect(try await Self.status(job.path, app: app, token: token).preparation == initial)
        }
    }

    @Test
    func workerExecutedAuditFailureRollsBackReadyFileAndIndex() async throws {
        let authority = ExportAuthorityFixture()
        try await TestApp.withApp(
            token: .researcher(groups: Self.groups),
            grantorAuthority: .init { actor in try await authority.authority(for: actor, groups: Self.groups) }
        ) { app, token in
            let job = try await Self.create(app: app, token: token)
            #expect(try await Self.submit(job.path, app: app, token: token).preparation == .queued)
            let sql = try #require(app.db as? any SQLDatabase)
            if app.db is any PostgresDatabase {
                try await sql.raw("""
                    CREATE TRIGGER reject_export_executed BEFORE INSERT ON audit_events FOR EACH ROW
                    WHEN (NEW.action = 'study.export.executed') EXECUTE FUNCTION trove_reject_audit_mutation()
                    """)
                    .run()
            } else {
                try await sql.raw("""
                    CREATE TRIGGER reject_export_executed BEFORE INSERT ON audit_events WHEN NEW.action = 'study.export.executed'
                    BEGIN SELECT RAISE(ABORT, 'Synthetic audit failure'); END
                    """)
                    .run()
            }
            let worker = try Self.worker(app)
            await #expect(throws: (any Error).self) {
                try await worker.tick()
            }
            try await Self.expectUnpublished(on: sql)
            #expect(try await StudyExportDispatch(sql: sql).preparation(for: job.id) == .queued)
        }
    }
}


extension StudyExportDispatchTests {
    private static func leaseAdvances(for job: UUID, tick: AsyncStream<Void>.Continuation, on sql: any SQLDatabase) async throws -> Bool {
        let query: SQLQueryString = """
            SELECT lease_expires_at FROM study_export_executions WHERE id = \(bind: job)
            """
        let initial = try #require(try await sql.raw(query).first()).decode(column: "lease_expires_at", as: Date.self)
        let deadline = ContinuousClock.now + .seconds(5)
        tick.yield(())
        while ContinuousClock.now < deadline {
            let expiry = try #require(try await sql.raw(query).first()).decode(column: "lease_expires_at", as: Date.self)
            if expiry > initial {
                return true
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    @Test(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil))
    func workerRenewsLeaseWhileOnlyPrimaryConnectionIsHeld() async throws {
        let storage = RecordingDownloadStorage()
        try await TestApp.withApp(
            token: .researcher(groups: Self.groups),
            storageProvider: storage,
            grantorAuthority: FrozenStudyExportTests.live,
            postgresConnectionsPerEventLoop: 1
        ) { app, token in
            let job = try await Self.create(app: app, token: token)
            try #require(try await Self.submit(job.path, app: app, token: token).preparation == .queued)
            let service = app.grove[StudyService.self]
            let repository = service.repository
            let sql = try #require(repository.database as? any SQLDatabase)
            let candidate = try #require(try await StudyExportDispatch(sql: sql).next())
            let ticks = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            defer { ticks.continuation.finish() }

            // The pending upload keeps execution from publishing or renewing in the publication transaction.
            await storage.beforeNextUpload {
                try await repository.database.transaction { transaction in
                    let pinnedSQL = try #require(transaction as? any SQLDatabase)
                    try await pinnedSQL.raw("SET TRANSACTION ISOLATION LEVEL READ COMMITTED").run()
                    try await repository.lockStudy(id: candidate.studyID, on: transaction)
                    let advanced = try await Self.leaseAdvances(for: candidate.jobID, tick: ticks.continuation, on: pinnedSQL)
                    try #require(advanced, "The first worker heartbeat must advance the lease while the primary connection is held")
                }
            }
            let actor = try await Self.identity().resolve(candidate, using: service.authorizationService.grantorAuthority)
            let ready = try await AuthContext.$current.withValue(actor) {
                try await service.executeStudyExport(studyID: candidate.studyID, id: candidate.jobID, dispatch: candidate) {
                    var iterator = ticks.stream.makeAsyncIterator()
                    _ = await iterator.next()
                }
            }
            #expect(ready.status == .ready)
            #expect(await !storage.hasPendingUploadAction)
        }
    }
}


extension StudyExportDispatchTests {
    /// The database's clock, `seconds` from now.
    private static func databaseTime(in seconds: Int, on sql: any SQLDatabase) -> SQLQueryString {
        sql.dialect.name == "sqlite"
            ? "\(StudyExportExecution.sqliteClock) + \(literal: seconds) / 86400.0"
            : "\(StudyExportExecution.postgresClock) + make_interval(secs => \(literal: seconds))"
    }

    @Test
    func aFailingExportWaitsLongerAfterEveryAttempt() async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: FrozenStudyExportTests.live) { app, token in
            let job = try await Self.create(app: app, token: token)
            _ = try await Self.submit(job.path, app: app, token: token)
            let dispatch = StudyExportDispatch(sql: try #require(app.db as? any SQLDatabase))
            var due = Date()
            for wait in [30.0, 60, 120, 240, 480, 900, 900] {
                let candidate = try #require(try await dispatch.next(now: due))
                try await StudyExportDispatch.recordFailure(candidate, denied: false, on: app.db, now: due)
                #expect(try await dispatch.next(now: due.addingTimeInterval(wait - 1)) == nil)
                due = due.addingTimeInterval(wait + 1)
            }
            let candidate = try #require(try await dispatch.next(now: due))
            try await StudyExportDispatch.recordFailure(candidate, denied: false, on: app.db, temporary: true, now: due)
            #expect(try await dispatch.next(now: due.addingTimeInterval(31)) != nil)
        }
    }

    /// The heartbeat has stopped when publication authorizes the captured pages again, which can take longer than the lease.
    @Test
    func publicationRenewsTheLeaseWhileItReadsTheCapturedPages() async throws {
        try await TestApp.withApp(token: .researcher(groups: Self.groups), grantorAuthority: FrozenStudyExportTests.live) { app, token in
            let job = try await Self.create(app: app, token: token)
            let service = app.grove[StudyService.self]
            let sql = try #require(app.db as? any SQLDatabase)
            let row = try #require(try await sql.raw("SELECT study_id FROM study_export_jobs WHERE id = \(bind: job.id)").first())
            let study = try row.decode(column: "study_id", as: UUID.self)
            let lease = try #require(try await StudyExportExecution(sql: sql).claim(job.id))
            let load: @Sendable (StudyExportExecution.Lease?) async throws -> Void = { lease in
                _ = try await service.exportTransaction(studyID: study) { actor, database, sql, _ in
                    try await service.loadExport(studyID: study, id: job.id, actor: actor, on: database, sql: sql, lease: lease).outputCount
                }
            }
            try await AuthContext.$current.withValue(FrozenTaskExportTests.exportActor()) {
                for renews in [false, true] {
                    try await sql.raw("""
                        UPDATE study_export_executions SET lease_expires_at = \(Self.databaseTime(in: 60, on: sql)) WHERE id = \(bind: job.id)
                        """)
                        .run()
                    try await load(renews ? lease : nil)
                    let renewed = try await sql.raw("""
                        SELECT id FROM study_export_executions
                        WHERE id = \(bind: job.id) AND lease_expires_at > \(Self.databaseTime(in: 120, on: sql))
                        """)
                        .first()
                    #expect((renewed != nil) == renews)
                }
                // Another worker's attempt replaced the lease.
                await #expect(throws: ServerError.self) { try await load(.init(jobID: job.id, attemptID: UUID())) }
            }
        }
    }

    /// The deferral is raised before the export runs; the worker handles it like one from the consent history.
    @Test
    func aClockDeferralKeepsTheJobForTheNextAttempt() async throws {
        let authority = ExportAuthorityFixture()
        try await TestApp.withApp(
            token: .researcher(groups: Self.groups),
            grantorAuthority: .init { actor in try await authority.authority(for: actor, groups: Self.groups) }
        ) { app, token in
            let job = try await Self.create(app: app, token: token)
            #expect(try await Self.submit(job.path, app: app, token: token).preparation == .queued)
            let now = Date()
            await authority.makeUnavailable(.deferred(until: now.addingTimeInterval(60), asOf: now, title: "Synthetic", detail: "Synthetic"))
            let worker = try Self.worker(app)
            await #expect { try await worker.tick() } throws: { ServerError.isClockDeferral($0) }
            let sql = try #require(app.db as? any SQLDatabase)
            let dispatch = try #require(try await sql.raw("SELECT denied FROM study_export_dispatch").first())
            #expect(try !dispatch.decode(column: "denied", as: Bool.self))
            await authority.restore()
            #expect(try await StudyExportDispatch(sql: sql).next(now: Date().addingTimeInterval(60))?.jobID == job.id)
            #expect(try await Self.status(job.path, app: app, token: token).preparation == .queued)
        }
    }
}
