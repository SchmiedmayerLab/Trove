// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import JWTKit
import SQLKit
import Testing
import TroveAPIServer
@testable import TroveServer
import VaporTesting


struct StudyExportBrowserDownloadTests {
    enum Outcome: CaseIterable {
        case released, cancelled, revoked, mismatchedArchive, auditFailure
    }

    enum TailAuthorityChange: CaseIterable {
        case withdrawal, capturedRetraction, unrelatedRetraction
    }

    actor Sessions {
        private var active = true
        private var pause = false
        private var isUnavailable = false
        private var pending: CheckedContinuation<Void, Never>?
        var isWaiting: Bool { pending != nil }

        func revoke() { active = false }
        func pauseVerification() { pause = true }

        /// The next session check fails like one that cannot reach the identity provider.
        func makeUnavailableOnce() { isUnavailable = true }

        func resumeVerification() {
            pause = false
            pending?.resume()
            pending = nil
        }

        func verify(_: StudyExportBrowserDownloads.Session) async throws {
            if pause {
                await withCheckedContinuation { pending = $0 }
            }
            if isUnavailable {
                isUnavailable = false
                throw ServerError(status: .serviceUnavailable, title: "Authorization Unavailable", detail: "Try again later")
            }
            guard active else { throw ServerError.forbidden }
        }
    }

    struct Transfer {
        let export: FrozenTaskExportTests.Export
        let form: Components.Schemas.StudyExportBrowserCapability
        let download: UUID
        let owner: String

        var base: String { export.path + "/browser-downloads" }
        var control: String { base + "/" + download.uuidString }

        func redeem(on app: Application) async throws -> TestingHTTPResponse {
            let path = StudyExportBrowserDownloadTests.replicaB(base + "/attachment")
            var request = TestingHTTPRequest(method: .POST, url: .init(path: path), headers: [:], body: .init())
            try request.content.encode(form, as: .urlEncodedForm)
            return try await app.testing().performTest(request: request)
        }

        func release(on app: Application, token: String? = nil) async throws -> TestingHTTPResponse {
            try await app.sendRequest(.POST, control + "/release") { $0.bearerAuth(token ?? owner) }
        }

        func cancel(on app: Application) async throws {
            let result = try await app.sendRequest(.POST, base + "/cancel") { try $0.content.encode(form, as: .urlEncodedForm) }
            #expect(result.status == .noContent)
        }

        func checkBeforeRelease(on app: Application) async throws {
            let progress = try await StudyExportBrowserDownloadTests.awaitReady(control, app: app, token: owner)
            #expect(try #require(Int(progress.bytesSent)) < export.data.count)
            let sql = try #require(app.db as? any SQLDatabase)
            let id = try export.manifest.id.requireId()
            let audits = try await sql.raw("""
                SELECT target_version FROM audit_events WHERE target_id = \(bind: id) AND target_version = 'download'
                """)
                .all()
            // The fixture uses the ordinary download once. The second audit is the attachment's.
            #expect(audits.count == 2)
            #expect(try await redeem(on: app).status == .forbidden)
        }

        func progress(on app: Application) async throws -> Components.Schemas.StudyExportBrowserProgress {
            let response = try await app.sendRequest(.GET, control) { $0.bearerAuth(owner) }
            try #require(response.status == .ok)
            return try response.content.decode(Components.Schemas.StudyExportBrowserProgress.self)
        }

        func checkDelivered(_ saved: TestingHTTPResponse, on app: Application) async throws {
            #expect(saved.status == .ok)
            let exportID = try export.manifest.id.requireId()
            let byteCount = try #require(export.manifest.byteCount)
            let disposition = "attachment; filename=\"study-export-\(exportID.uuidString.lowercased()).tar\""
            #expect(saved.headers.first(name: .contentDisposition) == disposition)
            #expect(saved.headers.first(name: .contentLength) == String(byteCount))
            #expect(Data(saved.body.readableBytesView) == export.data)
            let terminal = try await progress(on: app)
            #expect(terminal.state == .released && terminal.bytesSent == String(byteCount))
            #expect(try await release(on: app).status == .conflict)
            #expect(try await persisted(on: app) == ("released", 1))
        }

        func persisted(on app: Application) async throws -> (String, Int) {
            let sql = try #require(app.db as? any SQLDatabase)
            let job = try export.manifest.id.requireId()
            let row = try await sql.raw("SELECT state FROM browser_export_transfers WHERE id = \(bind: download)").first()
            let auditCount = try await sql.raw("""
                SELECT id FROM audit_events WHERE target_id = \(bind: job) AND target_version = 'browser-download-release'
                """)
                .all()
                .count
            return (try #require(row).decode(column: "state", as: String.self), auditCount)
        }
    }

    static func configuration(_ sessions: Sessions) throws -> StudyExportBrowserDownloads.Configuration {
        try .init(
            idleSeconds: 12,
            identity: .init(
                researcherRole: TestApp.researcherRole,
                participantRole: TestApp.participantRole,
                clientPolicy: .production,
                auditConfiguration: .init(applicationRevision: "test-revision")
            ),
            authorizeSession: { try await sessions.verify($0) }
        )
    }

    private static func replicaB(_ path: String) -> String {
        "replica-b/" + path
    }

    static func token(
        session: UUID,
        subject: String = "researcher-test-user",
        role: String = TestApp.researcherRole,
        groups: [String] = ["/Test Group/researcher", "/Test Group/data-reader", "/Test Group/principal-investigator"],
        expiration: Date = Date().addingTimeInterval(3600)
    ) async throws -> String {
        let keys = JWTKeyCollection()
        await keys.add(hmac: HMACKey(from: TestApp.testSecret), digestAlgorithm: .sha256, kid: "test-key")
        return try await TestApp.signToken(
            keys: keys,
            subject: subject,
            roles: [role],
            groups: role == TestApp.researcherRole ? groups : [],
            expiration: expiration,
            sessionID: session.uuidString
        )
    }

    private static func close(on app: Application, owner: String, second: Bool) async throws -> TestingHTTPResponse {
        let path = apiBasePath + "/exports/browser-downloads/close-session"
        return try await app.sendRequest(.POST, second ? replicaB(path) : path) { $0.bearerAuth(owner) }
    }

    private static func awaitReady(
        _ control: String, app: Application, token: String
    ) async throws -> Components.Schemas.StudyExportBrowserProgress {
        for _ in 0..<180 {
            let response = try await app.sendRequest(.GET, control) { $0.bearerAuth(token) }
            try #require(response.status == .ok)
            let progress = try response.content.decode(Components.Schemas.StudyExportBrowserProgress.self)
            try #require(progress.state != .failed)
            if progress.state == .ready {
                return progress
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw CancellationError()
    }

    static func makeExport(on app: Application, researcher: String?, owner: String) async throws -> FrozenTaskExportTests.Export {
        let assignment = try await TaskCompletionFixture.assign(app: app, researcher: researcher)
        let path = try await FrozenTaskExportTests.create(assignment.study, app: app, bearer: owner)
        return try await FrozenTaskExportTests.execute(path, app: app, bearer: owner)
    }

    private static func mint(
        on app: Application, export: FrozenTaskExportTests.Export, owner: String?, second: Bool = false, mismatched: Bool = false
    ) async throws -> TestingHTTPResponse {
        let base = export.path + "/browser-downloads"
        let digest = try #require(export.manifest.sha256)
        return try await app.sendRequest(.POST, second ? replicaB(base) : base) { request in
            request.bearerAuth(owner)
            try request.encodeJSONBody(Components.Schemas.StudyExportBrowserArchive(
                byteCount: String(export.data.count + (mismatched ? 1 : 0)), sha256: digest
            ))
        }
    }

    static func transfer(on app: Application, export: FrozenTaskExportTests.Export, owner: String) async throws -> Transfer {
        let result = try await mint(on: app, export: export, owner: owner)
        try #require(result.status == .ok)
        #expect(result.headers.first(name: .cacheControl) == "no-store")
        let value = try result.content.decode(Components.Schemas.StudyExportBrowserGrant.self)
        let form = Components.Schemas.StudyExportBrowserCapability(capability: value.capability)
        let transfer = try Transfer(export: export, form: form, download: value.downloadId.requireId(), owner: owner)
        #expect(try await transfer.release(on: app).status == .conflict)
        return transfer
    }

    private static func denyAudit(on app: Application) async throws {
        let sql = try #require(app.db as? any SQLDatabase)
        if sql.dialect.name == "sqlite" {
            try await sql.raw("""
                CREATE TRIGGER test_deny_release_audit BEFORE INSERT ON audit_events
                WHEN NEW.target_version = 'browser-download-release'
                BEGIN SELECT RAISE(ABORT, 'Synthetic audit refusal'); END
                """)
                    .run()
        } else {
            try await sql.raw("""
                CREATE FUNCTION public.test_deny_release_audit() RETURNS trigger LANGUAGE plpgsql AS $$
                BEGIN RAISE EXCEPTION 'Synthetic audit refusal'; END;
                $$
                """)
                    .run()
            try await sql.raw("""
                CREATE TRIGGER test_deny_release_audit BEFORE INSERT ON audit_events
                FOR EACH ROW WHEN (NEW.target_version = 'browser-download-release')
                EXECUTE FUNCTION public.test_deny_release_audit()
                """)
                    .run()
        }
    }

    private static func prepareDenial(_ outcome: Outcome, transfer: Transfer, on app: Application, sessions: Sessions) async throws {
        switch outcome {
        case .cancelled:
            try await transfer.cancel(on: app)
        case .revoked:
            await sessions.revoke()
        case .auditFailure:
            try await denyAudit(on: app)
        case .released, .mismatchedArchive:
            break
        }
    }

    @Test(arguments: Outcome.allCases)
    func authenticatedAttachmentAcrossReplicas(_ outcome: Outcome) async throws {
        let sessions = Sessions()
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: Self.configuration(sessions)
        ) { app, researcher in
            let session = UUID()
            let owner = try await Self.token(session: session)
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            if outcome == .mismatchedArchive {
                #expect(try await Self.mint(on: app, export: export, owner: owner, mismatched: true).status == .conflict)
                return
            }
            let transfer = try await Self.transfer(on: app, export: export, owner: owner)
            if outcome == .released {
                try await Self.checkCapabilityCredentials(transfer, on: app)
            }
            async let attachment = transfer.redeem(on: app)
            try await transfer.checkBeforeRelease(on: app)
            let replacement = try await Self.token(session: UUID())
            #expect(try await transfer.release(on: app, token: replacement).status == .forbidden)
            try await Self.prepareDenial(outcome, transfer: transfer, on: app, sessions: sessions)
            let response = try await transfer.release(on: app)
            if outcome == .released {
                #expect(response.status == .noContent)
                #expect(try await Self.close(on: app, owner: owner, second: true).status == .noContent)
                try await transfer.checkDelivered(attachment, on: app)
            } else {
                #expect(response.status != .noContent)
                do {
                    _ = try await attachment
                    Issue.record("An unauthorized attachment completed")
                } catch is CancellationError {
                    // The stream never sent the final bytes.
                }
                #expect(try await transfer.persisted(on: app) == (outcome == .cancelled ? "cancelled" : "failed", 0))
            }
        }
    }
}

extension StudyExportBrowserDownloadTests {
    // These bearer routes require a ready archive or a transfer owned by the current session.
    // The tests below exercise them with a real export and signed session tokens.
    static var bearerAuthRoutes: Set<String> {
        let base = "/\(apiBasePath)/studies/*/exports/*/browser-downloads"
        return ["POST \(base)", "GET \(base)/*", "POST \(base)/*/release"]
    }

    // Native forms use a target-bound capability in the body and reject Authorization.
    // Track them separately from the bearer matrix while checking registration in both directions.
    static var formCapabilityRoutes: Set<String> {
        let base = "/\(apiBasePath)/studies/*/exports/*/browser-downloads"
        return ["POST \(base)/attachment", "POST \(base)/cancel"]
    }

    private static func bufferedTailFixture(
        _ change: TailAuthorityChange, owner: String, researcher: String?, app: Application
    ) async throws -> (export: FrozenTaskExportTests.Export, change: @Sendable () async throws -> Void) {
        if change != .withdrawal {
            return try await FrozenStreamRetractionTests.browserRetraction(capturedRecord: change == .capturedRetraction, owner: owner, app: app)
        }
        let assignment = try await TaskCompletionFixture.assign(app: app, researcher: researcher)
        let path = try await FrozenTaskExportTests.create(assignment.study, app: app, bearer: owner)
        let export = try await FrozenTaskExportTests.execute(path, app: app, bearer: owner)
        let enrollment = try assignment.task.enrollmentId.requireId()
        return (export, {
            let withdrawn = try await AuthContext.$current.withValue(ClinicalEventStoreTests.participant) {
                try await app.grove[ParticipantEnrollmentService.self].withdraw(enrollmentId: enrollment)
            }
            try #require(withdrawn.withdrawnAt != nil)
        })
    }

    private static func checkCapabilityCredentials(_ transfer: Transfer, on app: Application) async throws {
        let wrongExport = transfer.export.path.split(separator: "/").dropLast().joined(separator: "/") + "/" + UUID().uuidString
        let unknown = Components.Schemas.StudyExportBrowserCapability(capability: String(repeating: "a", count: 64))
        for action in ["attachment", "cancel"] {
            let path = replicaB(transfer.base + "/" + action)
            let withBearer = try await app.sendRequest(.POST, path) {
                $0.bearerAuth(transfer.owner)
                try $0.content.encode(transfer.form, as: .urlEncodedForm)
            }
            #expect(withBearer.status == .unauthorized)
            let wrongCapability = try await app.sendRequest(.POST, path) { try $0.content.encode(unknown, as: .urlEncodedForm) }
            #expect(wrongCapability.status == .forbidden)
            let wrongTarget = replicaB(wrongExport + "/browser-downloads/" + action)
            let wrongExportResponse = try await app.sendRequest(.POST, wrongTarget) {
                try $0.content.encode(transfer.form, as: .urlEncodedForm)
            }
            #expect(wrongExportResponse.status == .forbidden)
        }
        #expect(try await transfer.persisted(on: app) == ("awaiting", 0))
    }

    @Test
    func browserControlRequiresBearerAndOwningSession() async throws {
        let configuration = try Self.configuration(Sessions())
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: configuration
        ) { app, researcher in
            let session = UUID()
            let owner = try await Self.token(session: session)
            let withoutInvestigator = try await Self.token(session: session, groups: ["/Test Group/researcher", "/Test Group/data-reader"])
            let otherSession = try await Self.token(session: UUID())
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            #expect(try await Self.mint(on: app, export: export, owner: nil).status == .unauthorized)
            #expect(try await Self.mint(on: app, export: export, owner: withoutInvestigator).status == .forbidden)
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT id FROM browser_export_transfers").all().isEmpty)

            let transfer = try await Self.transfer(on: app, export: export, owner: owner)
            let progress = try await app.sendRequest(.GET, transfer.control)
            #expect(progress.status == .unauthorized)
            let release = try await app.sendRequest(.POST, transfer.control + "/release")
            #expect(release.status == .unauthorized)
            let foreignProgress = try await app.sendRequest(.GET, transfer.control) { $0.bearerAuth(otherSession) }
            #expect(foreignProgress.status == .forbidden)
            #expect(try await transfer.release(on: app, token: otherSession).status == .forbidden)
            #expect(try await transfer.progress(on: app).state == .awaiting)
            #expect(try await transfer.persisted(on: app) == ("awaiting", 0))
        }
    }

    @Test(arguments: TailAuthorityChange.allCases)
    func changeAfterReleaseRechecksBufferedTail(change: TailAuthorityChange) async throws {
        let configuration = try Self.configuration(Sessions())
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: configuration
        ) { app, researcher in
            let owner = try await Self.token(session: UUID())
            let fixture = try await Self.bufferedTailFixture(change, owner: owner, researcher: researcher, app: app)
            let transfer = try await Self.transfer(on: app, export: fixture.export, owner: owner)
            let downloads = StudyExportBrowserDownloads(database: app.db, configuration: configuration)
            let controller = Controller(grove: app.grove, browserDownloads: downloads)
            let response = try await controller.redeemStudyExportBrowserDownload(.init(
                path: .init(studyId: fixture.export.manifest.studyId, exportId: fixture.export.manifest.id),
                body: .urlEncodedForm(transfer.form)
            ))
            var chunks = try response.ok.body.binary.makeAsyncIterator()
            let prefix = try #require(try await chunks.next())
            let bytes = fixture.export.data
            try #require(bytes.count <= StudyExportArchiveStorage.segmentSize)
            try #require(prefix.count < bytes.count && prefix.elementsEqual(bytes.prefix(prefix.count)))

            // The authority change commits after release and before the iterator can yield the buffered tail.
            try await StudyExportBrowserDownloads.$waitForReleasePoll.withValue({
                try await transfer.checkBeforeRelease(on: app)
                try #require(try await transfer.release(on: app).status == .noContent)
                try await fixture.change()
            }) {
                if change == .unrelatedRetraction {
                    let tail = try #require(try await chunks.next())
                    #expect(tail.elementsEqual(bytes.dropFirst(prefix.count)))
                } else {
                    await #expect {
                        _ = try await chunks.next()
                    } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }
                }
            }
            #expect(try await chunks.next() == nil)
            #expect(try await transfer.persisted(on: app) == ("released", 1))
            let sent = change == .unrelatedRetraction ? bytes.count : prefix.count
            #expect(try await transfer.progress(on: app).bytesSent == String(sent))
        }
    }

    @Test
    func closeFencesTabsAndInFlightMint() async throws {
        let sessions = Sessions()
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: Self.configuration(sessions)
        ) { app, researcher in
            let sid = UUID()
            let owner = try await Self.token(session: sid)
            let secondTab = try await Self.token(session: sid)
            let otherSession = try await Self.token(session: UUID())
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            let transfer = try await Self.transfer(on: app, export: export, owner: owner)
            #expect(try await Self.mint(on: app, export: export, owner: secondTab, second: true).status == .ok)
            await sessions.pauseVerification()
            async let inflight = Self.mint(on: app, export: export, owner: secondTab, second: true)
            do {
                for _ in 0..<120 {
                    if await sessions.isWaiting { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                #expect(await sessions.isWaiting)
                #expect(try await Self.close(on: app, owner: owner, second: false).status == .noContent)
                #expect(try await Self.close(on: app, owner: secondTab, second: true).status == .noContent)
            } catch {
                await sessions.resumeVerification()
                throw error
            }
            await sessions.resumeVerification()
            let refused = try await inflight
            #expect(refused.status == .forbidden)
            #expect(try await transfer.redeem(on: app).status == .forbidden)
            #expect(try await transfer.persisted(on: app) == ("cancelled", 0))
            #expect(try await Self.mint(on: app, export: export, owner: otherSession, second: true).status == .ok)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["TROVE_TEST_POSTGRES_PORT"] != nil))
    func postgresCloseWinsWhileReleaseChecksAuthority() async throws {
        let sessions = Sessions()
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: Self.configuration(sessions)
        ) { app, researcher in
            let owner = try await Self.token(session: UUID())
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            let transfer = try await Self.transfer(on: app, export: export, owner: owner)
            async let attachment = transfer.redeem(on: app)
            try await transfer.checkBeforeRelease(on: app)
            await sessions.pauseVerification()
            async let pending = transfer.release(on: app)
            do {
                for _ in 0..<120 {
                    if await sessions.isWaiting { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                try #require(await sessions.isWaiting)
                #expect(try await Self.close(on: app, owner: owner, second: true).status == .noContent)
            } catch {
                await sessions.resumeVerification()
                throw error
            }
            await sessions.resumeVerification()
            let response = try await pending
            #expect(response.status == .conflict)
            #expect(try await transfer.persisted(on: app) == ("cancelled", 0))
            do {
                _ = try await attachment
                Issue.record("An unauthorized attachment completed")
            } catch is CancellationError {
                // The stream never sent the final bytes.
            }
        }
    }

    @Test
    func closeRequiresInteractiveSessionWithoutStudyAccess() async throws {
        let sessions = Sessions()
        try await PublicationWorkflowFixtures.withApp(browserDownloads: Self.configuration(sessions)) { app, _ in
            let owner = try await Self.token(session: UUID(), subject: "participant-test-user", role: TestApp.participantRole)
            let unauthenticated = try await app.sendRequest(.POST, apiBasePath + "/exports/browser-downloads/close-session")
            #expect(unauthenticated.status == .unauthorized)
            #expect(try await Self.close(on: app, owner: owner, second: true).status == .noContent)
        }
    }
}
