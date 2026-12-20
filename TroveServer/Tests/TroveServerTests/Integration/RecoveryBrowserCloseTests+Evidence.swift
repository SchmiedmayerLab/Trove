// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import Foundation
import OpenAPIRuntime
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension RecoveryBrowserCloseTests {
    private static func replacementReplay(
        _ fixture: Fixture, session: Downloads.Session, on app: Application
    ) async throws -> RecoveryMembershipReplay {
        try await fixture.gates.transition(.fence)
        try await fixture.gates.transition(.replace(epoch: 2))
        let writer = fixture.gates.writer
        let gates = RecoveryGateRepository(
            writer: .init(environmentID: writer.environmentID, datasetGeneration: writer.datasetGeneration, writerEpoch: 2),
            database: app.db
        )
        return RecoveryMembershipReplay(
            gates: gates,
            store: fixture.store,
            epochStarts: fixture.epochs + [.init(epoch: 2, firstSequence: 2)],
            principal: fixture.replay.principal,
            verifiedBrowserSessions: [session.binding: session]
        )
    }

    @Test(arguments: [false, true])
    func revocationDuringSegmentAuthorizationStopsDelivery(tail: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app)
            let sessions = StudyExportBrowserDownloadTests.Sessions()
            var configuration = fixture.downloads.configuration
            configuration.authorizeSession = { try await sessions.verify($0) }
            let downloads = Downloads(database: app.db, configuration: configuration)
            let grant = try await fixture.mint()
            let transfer = try await downloads.redeem(target: fixture.target, capability: grant.capability)
            let body = StudyExportBrowserBody(
                source: HTTPBody("synthetic"),
                downloads: downloads,
                transfer: transfer,
                authorizeSegment: {
                    let phase = try await fixture.state(grant.id)
                    if phase == (tail ? "released" : "streaming") { await sessions.revoke() }
                }
            )
            var iterator = body.makeAsyncIterator()
            var sent = 0
            if tail {
                let prefix = try #require(try await iterator.next())
                sent = prefix.count
            }
            await Downloads.$waitForReleasePoll.withValue({
                try await fixture.release(grant.id, as: fixture.actor)
            }) {
                await #expect {
                    _ = try await iterator.next()
                } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }
            }
            #expect(try await fixture.sql.raw("""
                SELECT id FROM recovery_browser_transfers WHERE id = \(bind: grant.id)
                    AND delivery_id IS NULL AND confirmed_bytes = \(bind: sent)
                """)
                .all().count == 1)
            #expect(try await fixture.state(grant.id) == (tail ? "released" : "failed"))
        }
    }

    @Test(arguments: [false, true])
    func receiptRequiresOriginalEpochAndAuthorizedPredecessor(retired: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app, idleSeconds: retired ? 0.01 : 90)
            let grant = try await fixture.mint()
            let session = try Downloads.Session(fixture.actor)
            try await fixture.downloads.closeSession(fixture.actor)
            let key = fixture.gates.writer.prefix + "results/1"
            let bytes = try #require(try await fixture.store.read(key: key))
            let digest = RecoveryJournalEncoding.digest(bytes)
            let sql = fixture.sql
            if retired {
                try await Task.sleep(for: .milliseconds(30))
                try await Downloads.reap(on: sql, recovery: fixture.downloads.configuration.recovery)
            }
            try #require(try await sql.raw("""
                SELECT id FROM recovery_browser_transfers WHERE id = \(bind: grant.id) AND retired = \(bind: retired)
                """)
                .all().count == 1)
            let replay = try await Self.replacementReplay(fixture, session: session, on: app)
            try await replay.replay(sealedCut: 1, resultDigests: [digest])
            try await sql.raw("UPDATE recovery_browser_transfers SET epoch = 2 WHERE id = \(bind: grant.id)").run()
            await #expect(throws: retired ? RecoveryGateError.missingTarget : .mismatch) {
                try await replay.replay(sealedCut: 1, resultDigests: [digest])
            }
            try await sql.raw("""
                UPDATE recovery_browser_transfers SET epoch = 1, authorized_state = 'ready' WHERE id = \(bind: grant.id)
                """)
                .run()
            await #expect(throws: RecoveryGateError.mismatch) {
                try await replay.replay(sealedCut: 1, resultDigests: [digest])
            }
        }
    }
}


extension RecoveryBrowserCloseTests {
    @Test
    func replayReceiptRejectsLaterAuthorizedPredecessor() async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app)
            let grant = try await fixture.mint()
            let digest = try await fixture.append(grant.id, predecessor: .streaming)
            try await fixture.gates.transition(.fence)
            try await fixture.replay.replay(sealedCut: 0, resultDigests: [digest])
            #expect(try await fixture.state(grant.id) == "cancelled")
            try await fixture.sql.raw("""
                UPDATE recovery_browser_transfers SET authorized_state = 'ready' WHERE id = \(bind: grant.id)
                """)
                .run()
            for cut: UInt64 in [0, 1] {
                await #expect(throws: RecoveryGateError.mismatch) {
                    try await fixture.replay.replay(sealedCut: cut, resultDigests: [digest])
                }
            }
        }
    }

    @Test(arguments: [false, true])
    func confirmedQuiescedAttemptRequiresReadbackBeforeDecision(unexpectedResult: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app)
            let grant = try await fixture.mint()
            let binding = try Downloads.Session(fixture.actor).binding
            try await TaskCompletionFixture.failAudit(.browserExportSessionClosed, on: app)
            await #expect(throws: (any Error).self) { try await fixture.downloads.closeSession(fixture.actor) }
            let pending = try #require(try await fixture.gates.pendingBrowserClose(binding))
            let reservation = try #require(pending.reservation)
            let sql = fixture.sql
            try await sql.raw("DROP TRIGGER reject_task_audit ON audit_events").run()
            try #require(try await sql.raw("""
                UPDATE recovery_operations SET attempt_id = \(bind: UUID()), attempt_quiesced = true
                WHERE operation_id = \(bind: pending.operation.id) AND winner = reservation AND outbox IS NULL RETURNING operation_id
                """)
                .all().count == 1)
            if unexpectedResult {
                let existing = try RecoveryJournalResult(reservation: reservation, outcome: .rejected)
                try await fixture.store.inner.inject(key: fixture.gates.writer.prefix + "results/1", record: existing)
                await #expect(throws: RecoveryJournalError.conflictingBytes) { try await fixture.downloads.closeSession(fixture.actor) }
                #expect(try await fixture.state(grant.id) == "awaiting")
                #expect(try await fixture.gates.record(pending.operation.id).outbox == nil)
            } else {
                try await fixture.downloads.closeSession(fixture.actor)
                let sealed = try await fixture.gates.record(pending.operation.id)
                #expect(sealed.sealed && sealed.attemptID == nil && sealed.reservation == reservation)
                #expect(try await fixture.state(grant.id) == "cancelled")
                #expect(try await sql.raw("SELECT id FROM audit_events WHERE action = 'export.browser.session.closed'").all().count == 1)
            }
        }
    }

    @Test(arguments: [false, true])
    func ordinaryAuthorityWritesStillRequireDrain(team: Bool) async throws {
        try await TestApp.withApp { app, _ in
            let fixture = try await Fixture(app)
            let grant = try await fixture.mint()
            let downloads = fixture.downloads
            let transfer = try await downloads.redeem(target: fixture.target, capability: grant.capability)
            let delivery = try await downloads.beginDelivery(transfer, phase: .streaming, count: 1) {}
            let study = fixture.target.study
            let group = try #require(try await fixture.sql.raw("SELECT group_id FROM studies WHERE id = \(bind: study)")
                .first(decodingColumn: "group_id", as: UUID.self))
            let scopes = try RecoveryGateScopes(write: [team ? .team(group) : .study(team: group, study: study)])
            let tentative = try await fixture.gates.planRestriction(scopes) { transaction in
                let sql = try RecoveryBrowserClose.sql(transaction)
                return try await sql.raw("""
                    UPDATE recovery_browser_transfers SET confirmed_bytes = 1 WHERE id = \(bind: grant.id)
                    RETURNING confirmed_bytes
                    """)
                    .first(decodingColumn: "confirmed_bytes", as: Int64.self)
            }
            #expect(tentative == 1)
            #expect(try await fixture.sql.raw("""
                SELECT confirmed_bytes FROM recovery_browser_transfers WHERE id = \(bind: grant.id)
                """)
                .first(decodingColumn: "confirmed_bytes", as: Int64.self) == 0)
            await #expect(throws: RecoveryGateError.pending) { try await fixture.gates.effect(scopes) { _ in } }
            try await downloads.acknowledged(delivery, transfer: transfer, count: 1, tail: false)
            try await fixture.gates.effect(scopes) { _ in }
        }
    }
}
