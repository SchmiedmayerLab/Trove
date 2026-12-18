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
