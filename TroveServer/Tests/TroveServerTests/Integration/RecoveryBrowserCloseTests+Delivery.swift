// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import Foundation
import OpenAPIRuntime
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import Vapor


extension RecoveryBrowserCloseTests {
    private typealias Browser = StudyExportBrowserDownloadTests

    private struct Attachment: Sendable {
        let controller: Controller
        let actor: AuthContext
        let study: String
        let job: String
        let id: String
        let body: HTTPBody

        func release() async throws {
            _ = try await AuthContext.$current.withValue(actor) {
                try await controller.releaseStudyExportBrowserDownload(.init(path: .init(studyId: study, exportId: job, downloadId: id)))
            }
        }
    }

    private static func attachment(
        _ export: FrozenTaskExportTests.Export, sessions: Browser.Sessions, app: Application
    ) async throws -> Attachment {
        let actor = actor(subject: TeamFixtures.researcherSubject)
        var config = try Browser.configuration(sessions)
        if case .active(let runtime) = app.grove[ParticipantEnrollmentService.self].recovery {
            config.recovery = .active(runtime)
        } else {
            let principal = UUID()
            let gates = try RecoveryGateTests.Fixture().repository(for: app)
            config.recovery = .active(try RecoveryMembershipRuntime(
                gates: gates, store: RecoveryMembershipServiceTests.Store(), epochStarts: [.init(epoch: 1, firstSequence: 1)]
            ) { owner, _ in
                guard owner == actor.auditContext.actor else { throw RecoveryGateError.mismatch }
                return principal
            })
            try await gates.transition(.bootstrap)
            try await gates.transition(.activate)
        }
        let controller = Controller(grove: app.grove, browserDownloads: Downloads(database: app.db, configuration: config))
        let study = export.manifest.studyId
        let job = export.manifest.id
        let digest = try #require(export.manifest.sha256)
        let grant = try await AuthContext.$current.withValue(actor) {
            try await controller.createStudyExportBrowserDownload(.init(
                path: .init(studyId: study, exportId: job),
                body: .json(.init(byteCount: String(export.data.count), sha256: digest))
            )).ok.body.json
        }
        let response = try await controller.redeemStudyExportBrowserDownload(.init(
            path: .init(studyId: study, exportId: job), body: .urlEncodedForm(.init(capability: grant.capability))
        ))
        return try Attachment(controller: controller, actor: actor, study: study, job: job, id: grant.downloadId, body: response.ok.body.binary)
    }

    /// Force the deferred browser checks before the driver completes the transaction.
    static func expectBrowserDenial(_ update: SQLQueryString, on database: any Database, message: String) async throws {
        do {
            let _: Void = try await database.transaction { transaction in
                let sql = try await Downloads.transactionSQL(transaction)
                let changed = try await sql.raw("\(update) RETURNING 1").all()
                try #require(changed.count == 1)
                try await sql.raw("SET CONSTRAINTS public.browser_transfer_commit, public.browser_session_commit IMMEDIATE").run()
                // Roll back even if the guard unexpectedly allowed the change.
                throw RecoveryGateError.mismatch
            }
        } catch let error as PSQLError where error.serverInfo?[.sqlState] == "P0001" && error.serverInfo?[.message] == message {
            return
        }
    }

    @Test(arguments: [false, true])
    func controllerFencesTheReleasedTailUntilWriterSettlement(revokeSession: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let owner = try await Browser.token(session: UUID())
            let export = try await Browser.makeExport(on: app, researcher: researcher, owner: owner)
            try #require(export.data.count <= StudyExportArchiveStorage.segmentSize)
            let sessions = Browser.Sessions()
            let attachment = try await Self.attachment(export, sessions: sessions, app: app)
            var iterator = attachment.body.makeAsyncIterator()
            let prefix = try #require(try await iterator.next())
            #expect(prefix.count < export.data.count)
            let downloads = attachment.controller.browserDownloads
            try await Downloads.$waitForReleasePoll.withValue({
                try await attachment.release()
                if revokeSession { await sessions.revoke() }
            }) {
                if revokeSession {
                    await #expect(throws: (any Error).self) { _ = try await iterator.next() }
                } else {
                    let tail = try #require(try await iterator.next())
                    #expect(prefix.count + tail.count == export.data.count)
                    await #expect(throws: RecoveryGateError.pending) { try await downloads.closeSession(attachment.actor) }
                    // Settlement can acknowledge the exact final write under pending close.
                    let ended = try await iterator.next() == nil
                    #expect(ended)
                }
            }
            try await downloads.closeSession(attachment.actor)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT id FROM recovery_browser_transfers WHERE delivery_id IS NOT NULL").all().isEmpty)
        }
    }

    @Test
    func heldPrefixFencesCloseAndWriterReplacementWhileSiblingContinues() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app)
            let downloads = fixture.downloads
            let grant = try await fixture.mint()
            let transfer = try await downloads.redeem(target: fixture.target, capability: grant.capability)
            let dispatch = try await downloads.beginDelivery(transfer, phase: .streaming, count: 1) {}
            await #expect(throws: RecoveryGateError.inactive) { try await fixture.gates.transition(.fence) }
            await #expect(throws: RecoveryGateError.pending) { try await downloads.closeSession(fixture.actor) }
            let sibling = try await fixture.mint(Self.actor())
            _ = try await downloads.redeem(target: fixture.target, capability: sibling.capability)
            await #expect(throws: RecoveryGateError.mismatch) {
                try await downloads.acknowledged(UUID(), transfer: transfer, count: 1, tail: false)
            }
            try await downloads.acknowledged(dispatch, transfer: transfer, count: 1, tail: false)
            try await downloads.closeSession(fixture.actor)
            #expect(try await fixture.state(grant.id) == "cancelled")
            #expect(try await fixture.state(sibling.id) == "streaming")
        }
    }

    @Test
    func replacedWriterCannotResumeOrFailTheTransfer() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app)
            let grant = try await fixture.mint()
            let downloads = fixture.downloads
            let transfer = try await downloads.redeem(target: fixture.target, capability: grant.capability)
            try await fixture.gates.transition(.fence)
            try await fixture.gates.transition(.replace(epoch: 2))
            let writer = fixture.gates.writer
            let replacement = RecoveryGateRepository(
                writer: .init(environmentID: writer.environmentID, datasetGeneration: writer.datasetGeneration, writerEpoch: 2),
                database: app.db,
                attemptPool: fixture.gates.attemptPool
            )
            try await replacement.transition(.activate)
            await #expect(throws: RecoveryGateError.inactive) { try await downloads.ready(transfer) }
            await #expect(throws: RecoveryGateError.inactive) {
                _ = try await downloads.progress(target: fixture.target, id: grant.id, actor: fixture.actor)
            }
            await downloads.fail(transfer)
            #expect(try await fixture.state(grant.id) == "streaming")
            let runtime = try RecoveryMembershipRuntime(
                gates: replacement, store: fixture.store, epochStarts: fixture.epochs + [.init(epoch: 2, firstSequence: 1)]
            ) { _, _ in fixture.principal }
            let current = Downloads(database: app.db, configuration: .init(recovery: .active(runtime)))
            await #expect(throws: RecoveryGateError.mismatch) { try await current.ready(transfer) }
            await #expect(throws: RecoveryGateError.mismatch) {
                _ = try await current.progress(target: fixture.target, id: grant.id, actor: fixture.actor)
            }
        }
    }

    @Test
    func servingRoleNeedsPrivateAuthorizationForEveryAdvance() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { pair in
            let fixture = try await Fixture(pair.operatorApp)
            let sql = try #require(pair.database as? any SQLDatabase)
            let grant = try await fixture.mint()
            await #expect {
                try await sql.raw("SELECT id FROM public.recovery_browser_transfers").run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
            @Sendable
            func denied(_ state: String, from previous: String, message: String) async throws {
                try await Self.expectBrowserDenial(
                    "UPDATE browser_export_transfers SET state = \(bind: state) WHERE id = \(bind: grant.id) AND state = \(bind: previous)",
                    on: pair.database,
                    message: message
                )
                #expect(try await fixture.state(grant.id) == previous)
            }
            try await denied("streaming", from: "awaiting", message: "Browser transfer authorization required")
            let transfer = try await fixture.downloads.redeem(target: fixture.target, capability: grant.capability)
            try await denied("ready", from: "streaming", message: "Browser transfer authorization required")
            try await fixture.downloads.ready(transfer)
            try await denied("released", from: "ready", message: "Missing browser disclosure")
            try await fixture.release(grant.id, as: fixture.actor)
        }
    }
}


extension RecoveryBrowserCloseTests {
    @Test
    func confirmedSlotCannotBeRecreatedAfterAuditRollback() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app)
            let grant = try await fixture.mint()
            let session = try Downloads.Session(fixture.actor)
            try await TaskCompletionFixture.failAudit(.browserExportSessionClosed, on: app)
            await #expect(throws: (any Error).self) { try await fixture.downloads.closeSession(fixture.actor) }
            try await fixture.sql.raw("DROP TRIGGER reject_task_audit ON audit_events").run()
            let record = try #require(try await fixture.gates.pendingBrowserClose(session.binding))
            try #require(record.winnerDigest != nil && record.outbox == nil)
            let key = fixture.gates.writer.prefix + "reservations/1"
            await fixture.store.inner.remove(key: key)
            await #expect(throws: RecoveryJournalError.missingReservation) { try await fixture.downloads.closeSession(fixture.actor) }
            #expect(try await fixture.store.inner.read(key: key) == nil)
            #expect(try await fixture.state(grant.id) == "awaiting")
            #expect(try await fixture.gates.pendingBrowserClose(session.binding) == record)
        }
    }

    @Test
    func lostSuccessRetainsTheExactCloseAndRequiresVerifiedWriterHistory() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app)
            let grant = try await fixture.mint()
            let session = try Downloads.Session(fixture.actor)
            await fixture.store.loseNextResultReadback()
            await #expect(throws: (any Error).self) { try await fixture.downloads.closeSession(fixture.actor) }
            let pending = try #require(try await fixture.gates.pendingBrowserClose(session.binding))
            try #require(pending.outbox != nil)
            try await fixture.downloads.closeSession(fixture.actor)
            #expect(try await fixture.gates.record(pending.operation.id).outbox == pending.outbox)
            #expect(try await fixture.state(grant.id) == "cancelled")
            try await fixture.gates.transition(.fence)
            try await fixture.gates.transition(.replace(epoch: 2))
            let writer = fixture.gates.writer
            let gates = RecoveryGateRepository(
                writer: .init(environmentID: writer.environmentID, datasetGeneration: writer.datasetGeneration, writerEpoch: 2),
                database: app.db,
                attemptPool: fixture.gates.attemptPool
            )
            try await gates.transition(.activate)
            for first: UInt64 in [1, 2] {
                let runtime = try RecoveryMembershipRuntime(
                    gates: gates, store: fixture.store, epochStarts: fixture.epochs + [.init(epoch: 2, firstSequence: first)]
                ) { _, _ in fixture.principal }
                let downloads = Downloads(database: app.db, configuration: .init(recovery: .active(runtime)))
                if first == 1 {
                    await #expect(throws: RecoveryJournalError.wrongBinding) { try await downloads.closeSession(fixture.actor) }
                } else {
                    try await downloads.closeSession(fixture.actor)
                }
            }
        }
    }

    @Test
    func pendingExpirySkipsProtectedRowsAndRetirementNeedsIndependentOwner() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app, idleSeconds: 0.01)
            let grant = try await fixture.mint()
            let other = try await fixture.mint(Self.actor())
            await fixture.store.refuse("results")
            await #expect(throws: (any Error).self) { try await fixture.downloads.closeSession(fixture.actor) }
            let session = try Downloads.Session(fixture.actor)
            let record = try #require(try await fixture.gates.pendingBrowserClose(session.binding))
            let result = try #require(record.outbox)
            let digest = try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(result))
            try await Task.sleep(for: .milliseconds(30))
            let sql = fixture.sql
            try await Downloads.reap(on: sql, recovery: fixture.downloads.configuration.recovery)
            #expect(try await fixture.state(grant.id) == "cancelled")
            #expect(try await sql.raw("SELECT id FROM browser_export_transfers WHERE id = \(bind: other.id)").all().isEmpty)
            await fixture.store.refuse(nil)
            try await fixture.downloads.closeSession(fixture.actor)
            try await Downloads.reap(on: sql, recovery: fixture.downloads.configuration.recovery)
            #expect(try await sql.raw("SELECT id FROM browser_export_transfers").all().isEmpty)
            try await fixture.gates.transition(.fence)
            await #expect(throws: RecoveryGateError.missingTarget) {
                try await fixture.replay.replay(sealedCut: 1, resultDigests: [digest])
            }
            var replay = fixture.replay
            replay.verifiedBrowserSessions[session.binding] = session
            try await replay.replay(sealedCut: 1, resultDigests: [digest])
            try await sql.raw("UPDATE recovery_browser_transfers SET retirement_operation_id = NULL WHERE id = \(bind: grant.id)").run()
            await #expect(throws: RecoveryGateError.missingTarget) {
                try await replay.replay(sealedCut: 1, resultDigests: [digest])
            }
        }
    }
}


extension RecoveryBrowserCloseTests {
    private static func withdrawalRuntime(_ fixture: RecoveryGateTests.Fixture, app: Application) throws -> RecoveryMembershipMode {
        let participant = UUID()
        let researcherID = UUID()
        let researcher = Self.actor(subject: TeamFixtures.researcherSubject).auditContext.actor
        return try .active(RecoveryMembershipRuntime(
            gates: fixture.repository(for: app),
            store: RecoveryMembershipServiceTests.Store(),
            epochStarts: [.init(epoch: 1, firstSequence: 1)]
        ) { actor, _ in
            if actor == ClinicalEventStoreTests.participant.auditContext.actor {
                return participant
            }
            guard actor == researcher else { throw RecoveryGateError.mismatch }
            return researcherID
        })
    }

    @Test
    func enrollmentRegistrationFencesOutstandingBodyBeforeReadiness() async throws {
        let fixture = RecoveryGateTests.Fixture()
        try await TestApp.withApp(
            token: .researcher(groups: PublicationWorkflowFixtures.researcherPaths),
            validator: QuestionnaireWorkerReply.validator(),
            grantorAuthority: .init { actor in .init(issuer: actor.issuer, subject: actor.subject, enabled: true) },
            membershipRecovery: { try Self.withdrawalRuntime(fixture, app: $0) }
        ) { app, researcher in
            let gates = try fixture.repository(for: app)
            try await gates.transition(.bootstrap)
            try await gates.transition(.activate)
            let token = try await Browser.token(session: UUID())
            let export = try await Browser.makeExport(on: app, researcher: researcher, owner: token)
            let attachment = try await Self.attachment(export, sessions: Browser.Sessions(), app: app)
            let sql = try #require(app.db as? any SQLDatabase)
            let job = try attachment.job.requireId()
            let id = try #require(try await sql.raw("""
                SELECT enrollment_id FROM study_export_capture_members WHERE job_id = \(bind: job) LIMIT 1
                """)
                .first(decodingColumn: "enrollment_id", as: UUID.self))
            var iterator = attachment.body.makeAsyncIterator()
            let prefix = try #require(try await iterator.next())
            let service = app.grove[ParticipantEnrollmentService.self]
            let actor = ClinicalEventStoreTests.participant
            await AuthContext.$current.withValue(actor) {
                await #expect(throws: RecoveryGateError.pending) { try await service.withdraw(enrollmentId: id) }
            }
            let record = try #require(try await gates.pendingWithdrawal(id))
            #expect(record.outbox == nil)
            #expect(try await Enrollment.find(id, on: app.db)?.withdrawnAt == nil)
            await #expect(throws: RecoveryGateError.pending) { _ = try await iterator.next() }
            let withdrawn = try await AuthContext.$current.withValue(actor) { try await service.withdraw(enrollmentId: id) }
            #expect(withdrawn.withdrawnAt != nil)
            #expect(try await gates.record(record.operation.id).sealed)
            #expect(try await sql.raw("""
                SELECT id FROM recovery_browser_transfers WHERE export_id = \(bind: job)
                    AND delivery_id IS NULL AND confirmed_bytes = \(bind: prefix.count)
                """)
                .all().count == 1)
            try await attachment.controller.browserDownloads.closeSession(attachment.actor)
        }
    }
}


extension RecoveryBrowserCloseTests {
    private static func closeBlockedByRelease(_ downloads: Downloads) async throws -> Bool {
        guard case .active(let runtime) = downloads.configuration.recovery,
              let monitor = runtime.gates.attemptPool?.database as? any SQLDatabase else { throw RecoveryGateError.inactive }
        for _ in 0..<120 {
            if try await monitor.raw("""
                SELECT 1 FROM pg_stat_activity waiter JOIN pg_stat_activity holder ON holder.pid = ANY(pg_blocking_pids(waiter.pid))
                WHERE waiter.datname = current_database() AND holder.datname = waiter.datname
                    AND waiter.query LIKE '%trove_recovery_gate(%' AND holder.state = 'idle in transaction' LIMIT 1
                """)
                .all().count == 1 {
                return true
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    @Test
    func concurrentCloseDrainsReleaseAndStopsTheBufferedTail() async throws {
        try await PublicationWorkflowFixtures.withApp(validator: QuestionnaireWorkerReply.validator()) { app, researcher in
            let token = try await Browser.token(session: UUID())
            let export = try await Browser.makeExport(on: app, researcher: researcher, owner: token)
            try #require(export.data.count <= StudyExportArchiveStorage.segmentSize)
            let sessions = Browser.Sessions()
            let attachment = try await Self.attachment(export, sessions: sessions, app: app)
            var iterator = attachment.body.makeAsyncIterator()
            _ = try #require(try await iterator.next())
            let downloads = attachment.controller.browserDownloads
            await Downloads.$waitForReleasePoll.withValue({
                await sessions.pauseVerification()
                async let released: Void = attachment.release()
                for _ in 0..<120 {
                    if await sessions.isWaiting { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                let waiting = await sessions.isWaiting
                async let closed: Void = downloads.closeSession(attachment.actor)
                let blocked = try? await Self.closeBlockedByRelease(downloads)
                await sessions.resumeVerification()
                try #require(waiting && blocked == true)
                try await released
                try await closed
            }) {
                await #expect(throws: TroveServer.ServerError.self) { _ = try await iterator.next() }
            }
            let sql = try #require(app.db as? any SQLDatabase)
            let id = try attachment.id.requireId()
            let sent = try #require(try await sql.raw("SELECT bytes_sent FROM browser_export_transfers WHERE id = \(bind: id)")
                .first(decodingColumn: "bytes_sent", as: Int64.self))
            #expect(sent > 0 && sent < Int64(export.data.count))
            #expect(try await sql.raw("SELECT id FROM audit_events WHERE action = 'export.browser.session.closed'").all().count == 1)
        }
    }

    @Test
    func cancellationOfOneTransferLeavesIndependentAttemptUntouched() async throws {
        try await TestApp.withApp { app, _ in
            let first = try await Fixture(app)
            let original = try await first.mint()
            let second = try await StudyExportRecoveryClosureTests.capture(on: app.db)
            try await StudyExportExecution(sql: first.sql).enqueue(second.id)
            let archive = try await Self.publish(second.id, database: app.db, sql: first.sql)
            let target = Downloads.Target(study: second.studyID, export: second.id)
            let sibling = try await first.downloads.mint(target: target, actor: first.actor, descriptor: archive)
            let transfer = try await first.downloads.redeem(target: target, capability: sibling.capability)
            try await first.downloads.cancel(target: first.target, capability: original.capability)
            #expect(try await first.state(original.id) == "cancelled")
            try await first.downloads.checkStreaming(transfer)
            #expect(try await first.state(sibling.id) == "streaming")
        }
    }
}
