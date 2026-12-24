// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import SQLKit
import Testing
@testable import TroveServer
import VaporTesting


extension StudyExportBrowserDownloadTests {
    /// Creating a browser download applies the caller's grants at that request.
    @Test(arguments: [
        (["/Test Group/researcher", "/Test Group/data-exporter"], true),
        (["/Test Group/researcher", "/Test Group/principal-investigator"], true),
        (["/Test Group/researcher", "/Test Group/data-reader"], false),
        (["/Test Group/researcher", "/Test Group/audit-reader"], false),
        (["/Test Group/admin"], false)
    ])
    func creationAppliesTheExportGrantsOfTheCaller(groups: [String], creates: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: Self.configuration(Sessions())
        ) { app, researcher in
            let owner = try await Self.token(session: UUID())
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            try await TeamFixtures.synchronize(subject: TeamFixtures.researcherSubject, paths: groups, on: app.db)
            let response = try await Self.mint(on: app, export: export, owner: owner)
            #expect(response.status == (creates ? .ok : .forbidden))
            let sql = try #require(app.db as? any SQLDatabase)
            #expect(try await sql.raw("SELECT id FROM browser_export_transfers").all().count == (creates ? 1 : 0))
        }
    }

    /// The release of a browser download applies the owner's grants at that time: `data-exporter` and
    /// `principal-investigator` release the archive; `data-reader`, `audit-reader` and the administrator role do not.
    @Test(arguments: [
        (["/Test Group/researcher", "/Test Group/data-exporter"], true),
        (["/Test Group/researcher", "/Test Group/principal-investigator"], true),
        (["/Test Group/researcher", "/Test Group/data-reader"], false),
        (["/Test Group/researcher", "/Test Group/audit-reader"], false),
        (["/Test Group/admin"], false)
    ])
    func releaseAppliesTheExportGrantsOfTheOwner(groups: [String], releases: Bool) async throws {
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: Self.configuration(Sessions())
        ) { app, researcher in
            let owner = try await Self.token(session: UUID())
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            let transfer = try await Self.transfer(on: app, export: export, owner: owner)
            async let attachment = transfer.redeem(on: app)
            try await transfer.checkBeforeRelease(on: app)
            try await TeamFixtures.synchronize(subject: TeamFixtures.researcherSubject, paths: groups, on: app.db)
            let response = try await transfer.release(on: app)
            if releases {
                #expect(response.status == .noContent)
                try await transfer.checkDelivered(attachment, on: app)
            } else {
                #expect(response.status == .forbidden)
                do {
                    _ = try await attachment
                    Issue.record("An unauthorized attachment completed")
                } catch is CancellationError {
                    // The stream never sent the final bytes.
                }
                #expect(try await transfer.persisted(on: app).1 == 0)
            }
        }
    }
}


extension StudyExportBrowserDownloadTests {
    @Test
    func reaperCommitsTheRemovalOfExpiredSessionsOnly() async throws {
        try await TestApp.withApp { app, _ in
            let sql = try #require(app.db as? any SQLDatabase)
            let retained = String(repeating: "b", count: 64)
            for (key, expiry) in [(String(repeating: "a", count: 64), 0), (retained, Date().timeIntervalSince1970 + 3600)] {
                try await sql.raw("""
                    INSERT INTO browser_export_session_fences (session_key, closed, expires_at) VALUES (\(bind: key), true, \(bind: expiry))
                    """)
                    .run()
            }
            try await StudyExportBrowserDownloads.reap(on: app.db)
            #expect(try await sql.raw("SELECT session_key FROM browser_export_session_fences")
                .all(decodingColumn: "session_key", as: String.self) == [retained])
        }
    }

    /// The sessions cannot be read after the first deletion, so that deletion must not remain on its own.
    @Test
    func reaperKeepsTransfersWhenTheirSessionsCannotBeRemoved() async throws {
        try await PublicationWorkflowFixtures.withApp(
            validator: QuestionnaireWorkerReply.validator(), browserDownloads: Self.configuration(Sessions())
        ) { app, researcher in
            let owner = try await Self.token(session: UUID())
            let export = try await Self.makeExport(on: app, researcher: researcher, owner: owner)
            let transfer = try await Self.transfer(on: app, export: export, owner: owner)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("UPDATE browser_export_transfers SET expires_at = 0 WHERE id = \(bind: transfer.download)").run()
            try await sql.raw("ALTER TABLE browser_export_session_fences RENAME TO unavailable_fences").run()
            await #expect(throws: (any Error).self) { try await StudyExportBrowserDownloads.reap(on: app.db) }
            #expect(try await transfer.persisted(on: app) == ("awaiting", 0))
            try await sql.raw("ALTER TABLE unavailable_fences RENAME TO browser_export_session_fences").run()
            try await StudyExportBrowserDownloads.reap(on: app.db)
            #expect(try await sql.raw("SELECT id FROM browser_export_transfers").all().isEmpty)
        }
    }
}
