// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import Foundation
import SQLKit
import Testing
@testable import TroveServer
import Vapor


extension StudyExportPrivilegesTests {
    @Test
    func browserTransferAndSessionCloseUseRestrictedServingLogin() async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime { fixture in
            let sql = try #require(fixture.database as? any SQLDatabase)
            try await DatabaseRuntimePrivileges.validate(on: fixture.database)
            let job = try await StudyExportExecutionTests.createJob(on: fixture.operatorDatabase, sql: fixture.admin)
            let row = try #require(try await sql.raw("SELECT study_id FROM study_export_jobs WHERE id = \(bind: job)").first())
            let target = StudyExportBrowserDownloads.Target(study: try row.decode(column: "study_id", as: UUID.self), export: job)
            let downloads = StudyExportBrowserDownloads(database: fixture.database, configuration: .init())
            let actor = AuthContext(
                issuer: TestApp.issuer,
                subject: "browser-export-test",
                email: "browser-export@example.test",
                roles: [TestApp.researcherRole],
                groups: [],
                researcherRole: TestApp.researcherRole,
                participantRole: TestApp.participantRole,
                executingClientID: "trove-web",
                tokenExpiresAt: Date().addingTimeInterval(600),
                sessionID: UUID().uuidString.lowercased()
            )
            let storage = ObjectStorageService(provider: InMemoryObjectStorageProvider())
            let sink = try StudyExportArchiveSink(storage: storage, jobID: job)
            try await sink.write(Data("synthetic archive".utf8))
            let descriptor = try await sink.finish()
            let session = try StudyExportBrowserDownloads.Session(actor)
            let grant = try await downloads.mint(target: target, session: session, descriptor: descriptor)
            let redemption = try await downloads.redeem(target: target, capability: grant.capability)
            #expect(redemption.id == grant.id)
            #expect(try await downloads.progress(target: target, id: grant.id, session: session).state == .streaming)
            try await downloads.closeSession(actor)
            #expect(try await downloads.progress(target: target, id: grant.id, session: session).state == .cancelled)
            await #expect {
                _ = try await downloads.mint(target: target, session: session, descriptor: descriptor)
            } throws: { ($0 as? ServerError)?.status.code == 403 }
        }
    }

    @Test(arguments: [
        "SELECT bytes_sent FROM public.browser_export_transfers WHERE false",
        "INSERT INTO public.browser_export_session_fences DEFAULT VALUES",
        "UPDATE public.browser_export_session_fences SET closed = true WHERE false",
        "DELETE FROM public.browser_export_session_fences WHERE false"
    ])
    func cleanupCannotAccessBrowserTransfersOrFences(statement: String) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime(mode: .cleanup) { fixture in
            let sql = try #require(fixture.database as? any SQLDatabase)
            await #expect {
                try await sql.raw(SQLQueryString(statement)).run()
            } throws: { ($0 as? PSQLError)?.serverInfo?[.sqlState] == "42501" }
        }
    }

    @Test(arguments: [
        "SELECT ON public.browser_export_transfers",
        "SELECT (bytes_sent) ON public.browser_export_transfers",
        "INSERT ON public.browser_export_session_fences",
        "UPDATE (closed) ON public.browser_export_session_fences",
        "DELETE ON public.browser_export_session_fences"
    ])
    func cleanupCannotGainBrowserTransferOrFenceGrants(grant: String) async throws {
        try await DatabaseRuntimePrivilegesTests.withRuntime(mode: .cleanup) { fixture in
            try await DatabaseRuntimePrivileges.validate(on: fixture.database, mode: .cleanup)
            try await fixture.admin.raw("GRANT \(unsafeRaw: grant) TO \(ident: fixture.role)").run()
            await DatabaseRuntimePrivilegesTests.expectRejected(on: fixture.database, mode: .cleanup)
        }
    }
}
