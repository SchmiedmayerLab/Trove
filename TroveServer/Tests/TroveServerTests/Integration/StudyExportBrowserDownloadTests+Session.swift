// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import OpenAPIRuntime
import SQLKit
import Testing
@testable import TroveServer
import VaporTesting


extension StudyExportBrowserDownloadTests {
    /// Redeems the transfer and streams its archive in two chunks.
    private static func stream(
        _ transfer: Transfer, configuration: StudyExportBrowserDownloads.Configuration, on app: Application
    ) async throws -> HTTPBody {
        let downloads = StudyExportBrowserDownloads(database: app.db, configuration: configuration)
        let redemption = try await downloads.redeem(target: target(of: transfer), capability: transfer.form.capability)
        let bytes = [UInt8](transfer.export.data)
        let (chunks, continuation) = AsyncStream.makeStream(of: HTTPBody.ByteChunk.self)
        continuation.yield(bytes[..<(bytes.count / 2)])
        continuation.yield(bytes[(bytes.count / 2)...])
        continuation.finish()
        return StudyExportBrowserBody(
            source: HTTPBody(chunks, length: .known(Int64(bytes.count))),
            downloads: downloads,
            transfer: redemption,
            authorizeTail: {}
        )
        .body
    }

    private static func target(of transfer: Transfer) throws -> StudyExportBrowserDownloads.Target {
        try .init(study: transfer.export.manifest.studyId.requireId(), export: transfer.export.manifest.id.requireId())
    }

    /// A download stops once the session that created it has ended: between two chunks and also for the final bytes,
    /// whose release alone does not send them.
    @Test(arguments: [false, true])
    func endOfTheCreatingSessionStopsTheStream(whileWaiting: Bool) async throws {
        let sessions = Sessions()
        let configuration = try Self.configuration(sessions)
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: configuration
        ) { app, researcher in
            let owner = try await Self.token(session: UUID())
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            let transfer = try await Self.transfer(on: app, export: export, owner: owner)
            let body = try await Self.stream(transfer, configuration: configuration, on: app)
            var chunks = body.makeAsyncIterator()
            var sent = try #require(try await chunks.next()).count
            if whileWaiting {
                sent += try #require(try await chunks.next()).count
            } else {
                await sessions.revoke()
            }
            #expect(sent < export.data.count)
            await StudyExportBrowserDownloads.$waitForReleasePoll.withValue({
                try #require(try await transfer.release(on: app).status == .noContent)
                await sessions.revoke()
            }) {
                await #expect {
                    _ = try await chunks.next()
                } throws: { ($0 as? TroveServer.ServerError)?.status == .forbidden }
            }
            #expect(try await transfer.persisted(on: app) == (whileWaiting ? "released" : "failed", whileWaiting ? 1 : 0))
            #expect(try await transfer.progress(on: app).bytesSent == String(sent))
        }
    }

    @Test
    func redemptionRequiresTheUnexpiredTokenThatCreatedTheDownload() async throws {
        let configuration = try Self.configuration(Sessions())
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: configuration
        ) { app, researcher in
            let owner = try await Self.token(session: UUID())
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            let transfer = try await Self.transfer(on: app, export: export, owner: owner)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("UPDATE browser_export_transfers SET token_expires_at = 0 WHERE id = \(bind: transfer.download)").run()
            #expect(try await transfer.redeem(on: app).status == .forbidden)
            #expect(try await transfer.persisted(on: app) == ("awaiting", 0))
        }
    }
}
