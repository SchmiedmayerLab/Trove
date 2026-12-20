// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


@Suite(.enabled(if: Environment.get("TROVE_TEST_POSTGRES_PORT") != nil, "Requires isolated PostgreSQL"))
struct RecoveryBrowserCloseTests {
    typealias Downloads = StudyExportBrowserDownloads

    struct Fixture: Sendable {
        let actor: AuthContext
        let principal = UUID()
        let store = RecoveryMembershipServiceTests.Store()
        let epochs = [RecoveryJournal.EpochStart(epoch: 1, firstSequence: 1)]
        let gates: RecoveryGateRepository
        let downloads: Downloads
        let target: Downloads.Target
        let archive: StudyExportArchiveStorage.Descriptor
        let sql: any SQLDatabase

        var replay: RecoveryMembershipReplay {
            .init(gates: gates, store: store, epochStarts: epochs, principal: { [principal] _, _ in principal })
        }

        init(_ app: Application, idleSeconds: Double = 90) async throws {
            let actor = RecoveryBrowserCloseTests.actor()
            self.actor = actor
            let sql = try #require(app.db as? any SQLDatabase)
            self.sql = sql
            let header = try await StudyExportRecoveryClosureTests.capture(on: app.db)
            target = Downloads.Target(study: header.studyID, export: header.id)
            try await StudyExportExecution(sql: sql).enqueue(header.id)
            archive = try await RecoveryBrowserCloseTests.publish(header.id, database: app.db, sql: sql)
            let gates = try RecoveryGateTests.Fixture().repository(for: app)
            self.gates = gates
            let runtime = try RecoveryMembershipRuntime(gates: gates, store: store, epochStarts: epochs) { [principal] owner, _ in
                guard owner == actor.auditContext.actor else { throw RecoveryGateError.mismatch }
                return principal
            }
            downloads = Downloads(
                database: app.db, configuration: .init(recovery: .active(runtime), idleSeconds: idleSeconds, authorizeSession: { _ in })
            )
            try await gates.transition(.bootstrap)
            try await gates.transition(.activate)
        }

        func mint(_ owner: AuthContext? = nil) async throws -> Downloads.Grant {
            try await downloads.mint(target: target, actor: owner ?? actor, descriptor: archive)
        }

        func state(_ id: UUID) async throws -> String {
            try #require(try await sql.raw("SELECT state FROM browser_export_transfers WHERE id = \(bind: id)")
                .first(decodingColumn: "state", as: String.self))
        }

        func ready() async throws -> UUID {
            let grant = try await mint()
            let transfer = try await downloads.redeem(target: target, capability: grant.capability)
            try await downloads.ready(transfer)
            return grant.id
        }

        func release(_ id: UUID, as owner: AuthContext) async throws {
            let expected = try await downloads.pendingRelease(target: target, id: id, actor: owner)
            try await gates.transaction { transaction, sql in
                try await downloads.acceptRelease(expected, actor: owner, on: sql)
                let team = try #require(try await sql.raw("SELECT group_id FROM studies WHERE id = \(bind: target.study)")
                    .first(decodingColumn: "group_id", as: UUID.self))
                let event = AuditEvent(
                    context: owner.auditContext,
                    action: .exportDisclosure,
                    scope: .study(studyID: target.study, groupID: team),
                    target: .init(id: target.export, version: "browser-download-release")
                )
                try await AuditRepository.recordDisclosureIntent(event, on: transaction)
            }
        }

        func append(
            _ id: UUID?, attempt: UUID? = nil, owner: UUID? = nil, predecessor: Downloads.State = .ready
        ) async throws -> Data {
            var transfers: [RecoveryBrowserClose.Transfer] = []
            if let id {
                transfers.append(.init(
                    id: id,
                    studyID: target.study,
                    exportID: target.export,
                    attemptID: attempt ?? archive.scope.attemptID,
                    mintEpoch: 1,
                    predecessor: predecessor
                ))
            }
            let session = try Downloads.Session(actor)
            let request = RecoveryBrowserClose(browserSession: session.binding, principalID: owner ?? principal, transfers: transfers)
            let reservation = try RecoveryJournalReservation(
                binding: gates.writer, sequence: 1, operationID: UUID(), scopes: request.scopes, operation: .browserClose(request)
            )
            let effect = RecoveryBrowserCloseEffect(auditID: UUID(), effectiveAtMicroseconds: 1_800_000_000_000_000)
            let result = try RecoveryJournalResult(reservation: reservation, outcome: .browserClosed(effect))
            try await store.inner.inject(key: gates.writer.prefix + "reservations/1", record: reservation)
            try await store.inner.inject(key: gates.writer.prefix + "results/1", record: result)
            return try RecoveryJournalEncoding.digest(RecoveryJournalEncoding.encode(result))
        }
    }

    static func actor(subject: String = "synthetic-browser-owner") -> AuthContext {
        AuthContext(
            issuer: TestApp.researcherIssuer,
            subject: subject,
            email: "browser@example.test",
            roles: [],
            realm: .researcher,
            participantRole: TestApp.participantRole,
            executingClientID: "trove-web",
            tokenExpiresAt: Date().addingTimeInterval(600),
            sessionID: UUID().uuidString.lowercased()
        )
    }

    static func publish(_ job: UUID, database: any Database, sql: any SQLDatabase) async throws -> StudyExportArchiveStorage.Descriptor {
        let lease = try #require(try await StudyExportExecution(sql: sql).claim(job))
        let storage = ObjectStorageService(provider: InMemoryObjectStorageProvider())
        let sink = try StudyExportArchiveSink(storage: storage, jobID: job, attemptID: lease.attemptID)
        try await sink.write(Data("synthetic".utf8))
        let descriptor = try await sink.finish()
        try await database.transaction { transaction in
            let sql = try #require(transaction as? any SQLDatabase)
            try await StudyExportExecutionTests.insertBuild(lease, on: sql)
            let data = try JSONEncoder().encode(descriptor)
            try await sql.raw("""
                INSERT INTO study_export_files (id, attempt_id, manifest, record_count, content_descriptor)
                VALUES (\(bind: job), \(bind: lease.attemptID), \(bind: Data("{}".utf8)), 0, \(bind: data))
                """)
                .run()
        }
        return descriptor
    }

    @Test
    func pendingCloseFencesOnlyItsOwnGrantsAndRelease() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app)
            let ready = try await fixture.ready()
            let grant = try await fixture.mint()
            let streaming = try await fixture.mint()
            let downloads = fixture.downloads
            let transfer = try await downloads.redeem(target: fixture.target, capability: streaming.capability)
            await fixture.store.refuse("reservations")
            await #expect(throws: (any Error).self) { try await downloads.closeSession(fixture.actor) }
            await #expect(throws: RecoveryGateError.pending) { try await fixture.release(ready, as: fixture.actor) }
            await #expect(throws: RecoveryGateError.pending) {
                _ = try await downloads.redeem(target: fixture.target, capability: grant.capability)
            }
            await #expect(throws: RecoveryGateError.pending) {
                try await downloads.cancel(target: fixture.target, capability: streaming.capability)
            }
            await #expect(throws: RecoveryGateError.pending) { try await downloads.checkStreaming(transfer) }
            #expect(try await fixture.state(ready) == "ready")
            #expect(try await fixture.state(grant.id) == "awaiting")
            #expect(try await fixture.state(streaming.id) == "streaming")
            let sibling = try await fixture.mint(Self.actor())
            _ = try await downloads.redeem(target: fixture.target, capability: sibling.capability)
            await fixture.store.refuse(nil)
            try await downloads.closeSession(fixture.actor)
            for id in [ready, grant.id, streaming.id] {
                #expect(try await fixture.state(id) == "cancelled")
            }
            #expect(try await fixture.state(sibling.id) == "streaming")
            try await downloads.cancel(target: fixture.target, capability: sibling.capability)
            #expect(try await fixture.state(sibling.id) == "cancelled")
            #expect(try await fixture.sql.raw("SELECT id FROM audit_events WHERE action = 'study.export.disclosure'").all().isEmpty)
        }
    }

    @Test
    func auditRollbackAndLostResultRetryUseOneProof() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app)
            let grant = try await fixture.mint()
            let session = try Downloads.Session(fixture.actor)
            try await TaskCompletionFixture.failAudit(.browserExportSessionClosed, on: app)
            await #expect(throws: (any Error).self) { try await fixture.downloads.closeSession(fixture.actor) }
            let pending = try #require(try await fixture.gates.pendingBrowserClose(session.binding))
            #expect(pending.outbox == nil)
            #expect(try await fixture.state(grant.id) == "awaiting")
            try await fixture.sql.raw("DROP TRIGGER reject_task_audit ON audit_events").run()
            await fixture.store.refuse("results")
            await #expect(throws: (any Error).self) { try await fixture.downloads.closeSession(fixture.actor) }
            let committed = try await fixture.gates.record(pending.operation.id)
            #expect(!committed.sealed && committed.outbox != nil)
            #expect(try await fixture.state(grant.id) == "cancelled")
            await fixture.store.refuse(nil)
            try await fixture.downloads.closeSession(fixture.actor)
            try await fixture.downloads.closeSession(fixture.actor)
            let sealed = try await fixture.gates.record(pending.operation.id)
            #expect(sealed.sealed && sealed.outbox == committed.outbox)
            let bytes = try String(decoding: sealed.operation.requestBytes, as: UTF8.self)
            let privateValues = [session.issuer, session.subject, session.client, session.id, grant.capability, Downloads.digest(grant.capability)]
            let excluded = privateValues.allSatisfy { !bytes.contains($0) }
            #expect(excluded)
            #expect(try await fixture.sql.raw("SELECT id FROM audit_events WHERE action = 'export.browser.session.closed'").all().count == 1)
            #expect(try await fixture.sql.raw("SELECT operation_id FROM recovery_operations").all().count == 1)
        }
    }

    @Test
    func staleCheckpointCancelsEarlierPhaseOnceAndPreservesSibling() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app)
            let grant = try await fixture.mint()
            let sibling = try await fixture.mint(Self.actor())
            let digest = try await fixture.append(grant.id)
            try await fixture.gates.transition(.fence)
            await #expect(throws: RecoveryGateError.inactive) {
                try await fixture.downloads.cancel(target: fixture.target, capability: sibling.capability)
            }
            for cut: UInt64 in [0, 0, 1] {
                try await fixture.replay.replay(sealedCut: cut, resultDigests: [digest])
                #expect(try await fixture.state(grant.id) == "cancelled")
                #expect(try await fixture.state(sibling.id) == "awaiting")
            }
            #expect(try await fixture.sql.raw("SELECT id FROM audit_events WHERE action = 'export.browser.session.closed'").all().count == 1)
            try await fixture.gates.transition(.activate)
            await #expect(throws: (any Error).self) { _ = try await fixture.mint() }
            await #expect(throws: (any Error).self) {
                _ = try await fixture.downloads.redeem(target: fixture.target, capability: grant.capability)
            }
            _ = try await fixture.downloads.redeem(target: fixture.target, capability: sibling.capability)
        }
    }

    @Test(arguments: ["attempt", "principal", "missing"])
    func unprovenTransferRollsBackReceipt(mismatch: String) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app)
            let grant = try await fixture.mint()
            let digest = try await fixture.append(
                mismatch == "missing" ? UUID() : grant.id,
                attempt: mismatch == "attempt" ? UUID() : nil,
                owner: mismatch == "principal" ? UUID() : nil
            )
            try await fixture.gates.transition(.fence)
            await #expect(throws: (any Error).self) { try await fixture.replay.replay(sealedCut: 0, resultDigests: [digest]) }
            #expect(try await fixture.state(grant.id) == "awaiting")
            #expect(try await fixture.sql.raw("SELECT operation_id FROM recovery_operations").all().isEmpty)
            #expect(try await fixture.sql.raw("SELECT session_key FROM browser_export_session_fences WHERE closed").all().isEmpty)
        }
    }
}


extension RecoveryBrowserCloseTests {
    @Test
    func closeBeforeFirstMintRequiresIndependentOwnershipOnReplay() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app)
            let session = try Downloads.Session(fixture.actor).binding
            let digest = try await fixture.append(nil)
            try await fixture.gates.transition(.fence)
            await #expect(throws: RecoveryGateError.missingTarget) {
                try await fixture.replay.replay(sealedCut: 0, resultDigests: [digest])
            }
            var replay = fixture.replay
            replay.verifiedBrowserSessions[session] = try Downloads.Session(fixture.actor)
            try await replay.replay(sealedCut: 0, resultDigests: [digest])
            await #expect(throws: RecoveryGateError.missingTarget) {
                try await fixture.replay.replay(sealedCut: 1, resultDigests: [digest])
            }
            var contradictory = fixture.replay
            contradictory.verifiedBrowserSessions[session] = try Downloads.Session(Self.actor())
            await #expect(throws: RecoveryGateError.mismatch) {
                try await contradictory.replay(sealedCut: 1, resultDigests: [digest])
            }
            try await replay.replay(sealedCut: 1, resultDigests: [digest])
            try await fixture.gates.transition(.activate)
            await #expect(throws: (any Error).self) { _ = try await fixture.mint() }
            _ = try await fixture.mint(Self.actor())
        }
    }

    @Test
    func inactiveHandlerCannotUseActiveDatabase() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app)
            let inactive = Downloads(database: app.db, configuration: .init())
            let grant = try await fixture.mint()
            await #expect(throws: RecoveryGateError.inactive) { try await inactive.closeSession(fixture.actor) }
            await #expect(throws: RecoveryGateError.inactive) {
                _ = try await inactive.redeem(target: fixture.target, capability: grant.capability)
            }
            await #expect(throws: RecoveryGateError.inactive) {
                try await inactive.cancel(target: fixture.target, capability: grant.capability)
            }
            #expect(try await fixture.state(grant.id) == "awaiting")
            #expect(try await fixture.sql.raw("SELECT operation_id FROM recovery_operations").all().isEmpty)
        }
    }

    @Test
    func releaseRequiresTheAuthenticatedSessionAndDisclosure() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app)
            let id = try await fixture.ready()
            let session = try Downloads.Session(fixture.actor)
            let close: SQLQueryString = """
                UPDATE browser_export_session_fences SET closed = true WHERE session_key = \(bind: session.key) AND NOT closed
                """
            try await Self.expectBrowserDenial(
                "UPDATE browser_export_transfers SET state = 'released' WHERE id = \(bind: id) AND state = 'ready'",
                on: app.db,
                message: "Missing browser disclosure"
            )
            try await Self.expectBrowserDenial(close, on: app.db, message: "Browser close requires its recovery decision")
            await #expect(throws: (any Error).self) { try await fixture.release(id, as: Self.actor()) }
            #expect(try await fixture.state(id) == "ready")
            try await fixture.release(id, as: fixture.actor)
            // Even without remaining cancellable grants a bare close must have its own decision.
            try await Self.expectBrowserDenial(close, on: app.db, message: "Browser close requires its recovery decision")
            try await fixture.downloads.closeSession(fixture.actor)
            #expect(try await fixture.state(id) == "released")
            try await Self.expectBrowserDenial(
                "UPDATE browser_export_transfers SET state = 'awaiting' WHERE id = \(bind: id) AND state = 'released'",
                on: app.db,
                message: "Invalid browser transition"
            )
            #expect(try await fixture.state(id) == "released")
        }
    }
}
