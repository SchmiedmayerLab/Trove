// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


extension StudyExportBrowserDownloadTests.Transfer {
    fileprivate func remainingSeconds(on app: Application) async throws -> Double {
        let sql = try #require(app.db as? any SQLDatabase)
        let row = try await sql.raw("""
            SELECT expires_at - \(StudyExportBrowserDownloads.now(on: sql)) AS remaining FROM browser_export_transfers
            WHERE id = \(bind: download)
            """)
            .first()
        return try #require(row).decode(column: "remaining", as: Double.self)
    }
}


extension StudyExportBrowserDownloadTests {
    /// A release that was refused with 503 decided nothing. The browser repeats it, and the repetition is authorized again.
    @Test(arguments: [false, true])
    func aReleaseRefusedAsUnavailableCanBeRepeated(isRevoked: Bool) async throws {
        let sessions = Sessions()
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: Self.configuration(sessions)
        ) { app, researcher in
            let owner = try await Self.token(session: UUID())
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            let transfer = try await Self.transfer(on: app, export: export, owner: owner)
            async let attachment = transfer.redeem(on: app)
            try await transfer.checkBeforeRelease(on: app)
            await sessions.makeUnavailableOnce()
            #expect(try await transfer.release(on: app).status == .serviceUnavailable)
            #expect(try await transfer.persisted(on: app) == ("ready", 0))
            if isRevoked {
                await sessions.revoke()
                #expect(try await transfer.release(on: app).status == .forbidden)
                do {
                    _ = try await attachment
                    Issue.record("A revoked session must end the waiting download")
                } catch is CancellationError {}
                #expect(try await transfer.persisted(on: app) == ("failed", 0))
            } else {
                #expect(try await transfer.release(on: app).status == .noContent)
                try await transfer.checkDelivered(attachment, on: app)
            }
        }
    }

    /// The authorization can take longer than a transfer may stand still. An abandoned transfer still expires.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TROVE_TEST_POSTGRES_PORT"] != nil))
    func aReadyTransferOutlastsItsAuthorizationForALimitedTime() async throws {
        let sessions = Sessions()
        let configuration = try Self.configuration(sessions)
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: configuration
        ) { app, researcher in
            let owner = try await Self.token(session: UUID())
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            let transfer = try await Self.transfer(on: app, export: export, owner: owner)
            async let attachment = transfer.redeem(on: app)
            try await transfer.checkBeforeRelease(on: app)
            #expect(try await transfer.remainingSeconds(on: app) <= configuration.idleSeconds)
            await sessions.pauseVerification()
            async let pending = transfer.release(on: app)
            do {
                for _ in 0..<120 {
                    if await sessions.isWaiting { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                try #require(await sessions.isWaiting)
                let remaining = try await transfer.remainingSeconds(on: app)
                #expect(remaining > configuration.releaseSeconds - 60 && remaining <= configuration.releaseSeconds)
            } catch {
                await sessions.resumeVerification()
                throw error
            }
            await sessions.makeUnavailableOnce()
            await sessions.resumeVerification()
            let refused = try await pending
            #expect(refused.status == .serviceUnavailable)
            // Another release can still be running, so this one leaves the time of the transfer.
            #expect(try await transfer.remainingSeconds(on: app) > configuration.releaseSeconds - 60)
            #expect(try await transfer.release(on: app).status == .noContent)
            try await transfer.checkDelivered(attachment, on: app)
        }
    }

    /// Only the waiting response has the rest of the archive, so a refused query must not end it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TROVE_TEST_POSTGRES_PORT"] != nil))
    func aWaitingDownloadOutlastsABusyDatabase() async throws {
        var settings = try Self.configuration(Sessions())
        settings.idleSeconds = 90
        let configuration = settings
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: configuration
        ) { app, researcher in
            let owner = try await Self.token(session: UUID())
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            let transfer = try await Self.transfer(on: app, export: export, owner: owner)
            async let attachment = transfer.redeem(on: app)
            try await transfer.checkBeforeRelease(on: app)
            try await app.db.transaction { transaction in
                let sql = try #require(transaction as? any SQLDatabase)
                try await sql.raw("LOCK TABLE browser_export_transfers IN ACCESS EXCLUSIVE MODE").run()
                try await StudyExportDispatchDatabaseTests.waitForBlockedSession(on: sql)
                // Longer than the lock timeout of the waiting query.
                try await sql.raw("SELECT pg_sleep(6)").run()
            }
            #expect(try await transfer.release(on: app).status == .noContent)
            try await transfer.checkDelivered(attachment, on: app)
        }
    }
}
