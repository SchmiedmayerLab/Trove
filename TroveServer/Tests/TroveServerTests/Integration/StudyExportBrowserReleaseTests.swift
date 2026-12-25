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
    /// The researcher as authenticated with a token that has expired since, unless a test needs a valid one.
    private static func authenticated(
        sessionID: String?, clientID: String = KeycloakClientPolicy.defaultDashboardClientID, expiresAt: Date = Date(timeIntervalSince1970: 1)
    ) -> AuthContext {
        AuthContext(
            issuer: TestApp.issuer,
            subject: "researcher-test-user",
            email: "researcher@example.test",
            roles: [TestApp.researcherRole],
            groups: FrozenStudyExportTests.groups,
            researcherRole: TestApp.researcherRole,
            participantRole: TestApp.participantRole,
            executingClientID: clientID,
            tokenExpiresAt: expiresAt,
            sessionID: sessionID
        )
    }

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

    /// A token only has to be valid when its request is authenticated. From then on the live session decides.
    @Test
    func aBrowserDownloadDoesNotDependOnItsExpiredToken() async throws {
        let configuration = try Self.configuration(Sessions())
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: configuration
        ) { app, researcher in
            let owner = try await Self.token(session: UUID())
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            let (study, id) = (export.manifest.studyId, export.manifest.id)
            let archive = try Components.Schemas.StudyExportBrowserArchive(
                byteCount: String(export.data.count), sha256: #require(export.manifest.sha256)
            )
            let downloads = StudyExportBrowserDownloads(database: app.db, configuration: configuration)
            let controller = Controller(grove: app.grove, browserDownloads: downloads)
            let actor = Self.authenticated(sessionID: UUID().uuidString)
            let grant = try await AuthContext.$current.withValue(actor) {
                try await controller.createStudyExportBrowserDownload(.init(
                    path: .init(studyId: study, exportId: id), body: .json(archive)
                )).ok.body.json
            }
            let transfer = try Transfer(
                export: export, form: .init(capability: grant.capability), download: grant.downloadId.requireId(), owner: owner
            )
            let started = try await Self.startedAttachment(transfer, configuration: configuration, on: app)
            let progress = try await AuthContext.$current.withValue(actor) {
                try await controller.getStudyExportBrowserDownload(.init(
                    path: .init(studyId: study, exportId: id, downloadId: grant.downloadId)
                )).ok.body.json
            }
            #expect(progress.state == .streaming)
            var chunks = started.rest
            try await StudyExportBrowserDownloads.$waitForReleasePoll.withValue({
                _ = try await AuthContext.$current.withValue(actor) {
                    try await controller.releaseStudyExportBrowserDownload(.init(
                        path: .init(studyId: study, exportId: id, downloadId: grant.downloadId)
                    )).noContent
                }
            }) {
                let tail = try #require(try await chunks.next())
                #expect(Data(started.prefix) + Data(tail) == export.data)
            }
        }
    }

    /// The command line and the file dialog of the web app receive the archive as the answer to their own request.
    @Test
    func aDirectDownloadRequiresTheLiveSessionOrAValidToken() async throws {
        let sessions = Sessions()
        let configuration = try Self.configuration(sessions)
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: configuration
        ) { app, researcher in
            let owner = try await Self.token(session: UUID())
            let study = try await TaskCompletionFixture.assign(app: app, researcher: researcher).study
            let path = try await FrozenTaskExportTests.create(study, app: app, bearer: owner)
            let id = try #require(path.split(separator: "/").last.map(String.init)).requireId()
            let tokenOnly = Self.authenticated(sessionID: nil, clientID: "trove-cli", expiresAt: .distantFuture)
            let manifest = try await AuthContext.$current.withValue(tokenOnly) {
                try await app.grove[StudyService.self].executeStudyExport(studyID: study, id: id, archiveSegmentSize: 512)
            }
            let byteCount = try #require(manifest.byteCount)
            try #require(byteCount > 1024)
            let downloads = StudyExportBrowserDownloads(database: app.db, configuration: configuration)
            let controller = Controller(grove: app.grove, browserDownloads: downloads)
            let download = { @Sendable (actor: AuthContext) async throws -> HTTPBody in
                try await AuthContext.$current.withValue(actor) {
                    try await controller.downloadStudyExport(.init(path: .init(studyId: study.uuidString, exportId: manifest.id))).ok.body.binary
                }
            }
            let archive = try await Data(collecting: download(tokenOnly), upTo: byteCount)
            #expect(archive.count == byteCount)
            let expired = Self.authenticated(sessionID: UUID().uuidString)
            #expect(try await Data(collecting: download(expired), upTo: byteCount) == archive)

            var parts = try await download(expired).makeAsyncIterator()
            let first = try #require(try await parts.next())
            #expect(first.count < byteCount)
            await sessions.revoke()
            await #expect {
                _ = try await parts.next()
            } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }

            await #expect {
                _ = try await download(Self.authenticated(sessionID: nil, clientID: "trove-cli"))
            } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }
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
        var settings = try Self.configuration(sessions)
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
            #expect(try await transfer.remainingSeconds(on: app) <= configuration.idleSeconds)
            await sessions.pauseVerification()
            async let pending = transfer.release(on: app)
            do {
                try await sessions.waitUntilPaused()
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
