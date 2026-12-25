// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import Synchronization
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

    /// Lets the token end that authorizes the attachment.
    fileprivate func expireToken(on app: Application) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        try await sql.raw("UPDATE browser_export_transfers SET token_expires_at = 1 WHERE id = \(bind: download)").run()
    }

    fileprivate func hasCurrentToken(on app: Application) async throws -> Bool {
        let sql = try #require(app.db as? any SQLDatabase)
        let row = try await sql.raw("""
            SELECT id FROM browser_export_transfers
            WHERE id = \(bind: download) AND token_expires_at > \(StudyExportBrowserDownloads.now(on: sql))
            """)
            .first()
        return row != nil
    }
}


extension StudyExportBrowserDownloadTests {
    /// A large archive takes longer than an access token lasts. The attachment continues while its session presents newer ones.
    @Test(arguments: [true, false])
    func anAttachmentContinuesWithTheLatestTokenOfItsSession(isRenewed: Bool) async throws {
        let configuration = try Self.configuration(Sessions())
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: configuration
        ) { app, researcher in
            let owner = try await Self.token(session: UUID())
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            let transfer = try await Self.transfer(on: app, export: export, owner: owner)
            let downloads = StudyExportBrowserDownloads(database: app.db, configuration: configuration)
            let response = try await Controller(grove: app.grove, browserDownloads: downloads).redeemStudyExportBrowserDownload(.init(
                path: .init(studyId: export.manifest.studyId, exportId: export.manifest.id), body: .urlEncodedForm(transfer.form)
            ))
            var chunks = try response.ok.body.binary.makeAsyncIterator()
            let prefix = try #require(try await chunks.next())
            try await transfer.expireToken(on: app)
            #expect(try await transfer.progress(on: app).state == .streaming)
            #expect(try await transfer.hasCurrentToken(on: app))

            try await StudyExportBrowserDownloads.$waitForReleasePoll.withValue({
                try await transfer.expireToken(on: app)
                try #require(try await transfer.release(on: app).status == .noContent)
                try #require(try await transfer.hasCurrentToken(on: app))
                if !isRenewed {
                    try await transfer.expireToken(on: app)
                }
            }) {
                if isRenewed {
                    let tail = try #require(try await chunks.next())
                    #expect(Data(prefix) + Data(tail) == export.data)
                } else {
                    await #expect {
                        _ = try await chunks.next()
                    } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }
                }
            }
        }
    }

    /// The token still names the groups. Only the current access tells that the researcher lost them.
    @Test
    func progressRequiresCurrentAccessToTheStudy() async throws {
        let hasAccess = Mutex(true)
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(),
            grantorAuthority: .init { actor in
                let groups = hasAccess.withLock { $0 } ? FrozenStudyExportTests.groups : ["/Test Group/researcher"]
                return .init(
                    issuer: actor.issuer, subject: actor.subject, enabled: true, roles: [TestApp.researcherRole], groups: groups
                )
            },
            browserDownloads: Self.configuration(Sessions())
        ) { app, researcher in
            let owner = try await Self.token(session: UUID())
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            let transfer = try await Self.transfer(on: app, export: export, owner: owner)
            #expect(try await transfer.progress(on: app).state == .awaiting)
            hasAccess.withLock { $0 = false }
            let refused = try await app.sendRequest(.GET, transfer.control) { $0.bearerAuth(owner) }
            #expect(refused.status == .forbidden)
        }
    }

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
