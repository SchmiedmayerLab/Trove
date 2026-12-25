// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import OpenAPIRuntime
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
}


extension StudyExportBrowserDownloadTests {
    /// Takes the first part of the attachment and returns the iterator that asks for the rest.
    private static func startedAttachment(
        _ transfer: Transfer, configuration: StudyExportBrowserDownloads.Configuration, on app: Application
    ) async throws -> (prefix: HTTPBody.ByteChunk, rest: HTTPBody.AsyncIterator) {
        let downloads = StudyExportBrowserDownloads(database: app.db, configuration: configuration)
        let controller = Controller(grove: app.grove, browserDownloads: downloads)
        let manifest = transfer.export.manifest
        let response = try await controller.redeemStudyExportBrowserDownload(.init(
            path: .init(studyId: manifest.studyId, exportId: manifest.id), body: .urlEncodedForm(transfer.form)
        ))
        var chunks = try response.ok.body.binary.makeAsyncIterator()
        let prefix = try #require(try await chunks.next())
        return (prefix, chunks)
    }

    /// The session decides about each part, also after its last request was still authorized. An identity provider that does not
    /// answer has not confirmed the session, so the part waits for it.
    @Test(arguments: [true, false])
    func eachPartRequiresTheLiveSession(isRevoked: Bool) async throws {
        let sessions = Sessions()
        let configuration = try Self.configuration(sessions)
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: configuration
        ) { app, researcher in
            let owner = try await Self.token(session: UUID())
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            let transfer = try await Self.transfer(on: app, export: export, owner: owner)
            let started = try await Self.startedAttachment(transfer, configuration: configuration, on: app)
            #expect(try await transfer.progress(on: app).state == .streaming)
            var chunks = started.rest
            let waits = Mutex(0)
            try await StudyExportBrowserDownloads.$waitForReleasePoll.withValue({
                try #require(try await transfer.release(on: app).status == .noContent)
                if isRevoked { await sessions.revoke() } else { await sessions.makeUnavailableOnce() }
            }) {
                try await StudyService.$waitForIdentityProvider.withValue({ waits.withLock { $0 += 1 } }) {
                    if isRevoked {
                        await #expect {
                            _ = try await chunks.next()
                        } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }
                    } else {
                        let tail = try #require(try await chunks.next())
                        #expect(Data(started.prefix) + Data(tail) == export.data)
                    }
                }
            }
            #expect(waits.withLock { $0 } == (isRevoked ? 0 : 1))
        }
    }

    /// The token only has to be valid when a request starts. The release holds its transaction until the token has expired.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TROVE_TEST_POSTGRES_PORT"] != nil))
    func aDownloadOutlastsTheTokenThatStartedIt() async throws {
        let sessions = Sessions()
        let configuration = try Self.configuration(sessions)
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: configuration
        ) { app, researcher in
            let session = UUID()
            let owner = try await Self.token(session: session)
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            let expiration = Date().addingTimeInterval(20)
            let short = try await Self.token(session: session, expiration: expiration)
            let transfer = try await Self.transfer(on: app, export: export, owner: short)
            async let attachment = transfer.redeem(on: app)
            try await transfer.checkBeforeRelease(on: app)
            await sessions.pauseVerification()
            async let release = transfer.release(on: app)
            do {
                for _ in 0..<120 {
                    if await sessions.isWaiting { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                try #require(await sessions.isWaiting)
                try await Task.sleep(for: .seconds(max(0, expiration.timeIntervalSinceNow) + 1))
            } catch {
                await sessions.resumeVerification()
                throw error
            }
            await sessions.resumeVerification()
            #expect(try await release.status == .noContent)
            #expect(try await transfer.release(on: app).status == .unauthorized)
            let saved = try await attachment
            #expect(Data(saved.body.readableBytesView) == export.data)
        }
    }

    /// The token still names the groups. Only the current access tells that the researcher lost them.
    @Test
    func progressRequiresCurrentAccessToTheStudy() async throws {
        let hasAccess = Mutex(true)
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(),
            grantorAuthority: .init { actor in
                let groups = ["/Test Group/admin"] + (hasAccess.withLock { $0 } ? FrozenStudyExportTests.groups : [])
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
